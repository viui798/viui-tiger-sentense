-- TigerClaw-style sentence lattice for Rime, with optional Lua KN scoring.
-- Lexicon data is loaded from plain-text files (see load_lexicon_data below),
-- so users can edit or replace the code table without re-running exporters.
-- Pure Lua TCSKNM03 Q8 fivegram reader with paged I/O and bounded caches.
local features = require("tiger_sentence_features")
local BOS = "\2"
local EOS = "\3"
local ISOLATION_CACHE_ENTRIES = 8192
local learning = require("tiger_sentence_learning")
local backspace = require("tiger_sentence_backspace")
local characters = require("tiger_sentence_characters")
local learning_index, learning_mode, learning_affected = nil, "", false
local learning_submit -- defined with the host submission adapter below

-- 加词模块（`` ` `` 造词）的用户词库：整句搜句时也要能用上，见 rebuild_lexicon。
-- 两个模块都由 rime.lua 加载，这里惰性取用，取不到就当作没有用户词。
-- 注意：主 chunk 的局部变量已接近 Lua 的 200 上限，桥接只用这一个 local。
zaoci_bridge = { checked = false, module = nil }

function zaoci_bridge.ref()
    if not zaoci_bridge.checked then
        zaoci_bridge.checked = true
        local ok, module = pcall(require, "tiger_zaoci")
        if ok and type(module) == "table" and type(module.lexicon_entries) == "function" then
            zaoci_bridge.module = module
        end
    end
    return zaoci_bridge.module
end

function zaoci_bridge.version()
    local module = zaoci_bridge.ref()
    if not module then return 0 end
    local ok, version = pcall(module.store_version)
    if ok and type(version) == "number" then return version end
    return 0
end

function zaoci_bridge.entries()
    local module = zaoci_bridge.ref()
    if not module then return nil end
    local ok, entries = pcall(module.lexicon_entries)
    if not ok or type(entries) ~= "table" then return nil end
    return entries
end

-- 自造词标记：整句菜单里给自造词候选补上「〔自造词〕」，与虎单/虎词一致
function zaoci_bridge.is_user_word(word)
    local module = zaoci_bridge.ref()
    if not module or type(module.is_user_word) ~= "function" then return false end
    local ok, value = pcall(module.is_user_word, word)
    return ok and value == true
end

local performance = {
    decode_calls = 0,
    decode_total_ms = 0.0,
    decode_max_ms = 0.0,
    page_misses = 0,
    page_bytes = 0,
    early_evidence_builds = 0,
    isolation_hits = 0,
    isolation_misses = 0,
    last = nil
}

local function record_decode(started)
    local elapsed = (os.clock() - started) * 1000
    performance.decode_calls = performance.decode_calls + 1
    performance.decode_total_ms = performance.decode_total_ms + elapsed
    performance.decode_max_ms = math.max(performance.decode_max_ms, elapsed)
end

local function finish_performance_sample()
    if performance.decode_calls == 0 then return end
    local sample = {
        decode_calls = performance.decode_calls,
        decode_total_ms = performance.decode_total_ms,
        decode_max_ms = performance.decode_max_ms,
        page_misses = performance.page_misses,
        page_bytes = performance.page_bytes,
        early_evidence_builds = performance.early_evidence_builds,
        isolation_hits = performance.isolation_hits,
        isolation_misses = performance.isolation_misses
    }
    performance.last = sample
    performance.decode_calls = 0
    performance.decode_total_ms = 0.0
    performance.decode_max_ms = 0.0
    performance.page_misses = 0
    performance.page_bytes = 0
    performance.early_evidence_builds = 0
    performance.isolation_hits = 0
    performance.isolation_misses = 0
end

local reset_decode_cache -- forward declaration; assigned below
local clear_model_dependent_caches -- forward declaration; assigned below

-- Plain-text lexicon data.
--   tiger_sentence.codes.txt             "text\tcode", line order = rank
--   tiger_sentence.char_ranks.txt         one character per line, in rank order
--   tiger_sentence.full_code_whitelist.txt whitelist characters
-- Lookup order: user data directory, then shared data directory. Missing
-- ranks disable the isolation penalty and the common-character filter.

local function character_at(text, index)
    local byte = text:byte(index)
    if not byte then
        return nil, index
    end
    local length = 1
    if byte >= 0xF0 then
        length = 4
    elseif byte >= 0xE0 then
        length = 3
    elseif byte >= 0xC0 then
        length = 2
    end
    return text:sub(index, index + length - 1), index + length
end

local function utf_chars(text)
    local chars = {}
    if utf8 and utf8.codes then
        for _, codepoint in utf8.codes(text) do
            chars[#chars + 1] = utf8.char(codepoint)
        end
        return chars
    end
    local index = 1
    while index <= #text do
        local character
        character, index = character_at(text, index)
        chars[#chars + 1] = character
    end
    return chars
end

local function utf_length(text)
    if utf8 and utf8.len then
        local length = utf8.len(text)
        if length then
            return length
        end
    end
    local count = 0
    local index = 1
    while index <= #text do
        _, index = character_at(text, index)
        count = count + 1
    end
    return count
end

local function utf_common_prefix(left, right)
    local left_index, right_index = 1, 1
    local last_left = 0
    while left_index <= #left and right_index <= #right do
        local left_character, next_left = character_at(left, left_index)
        local right_character, next_right = character_at(right, right_index)
        if left_character ~= right_character then
            break
        end
        last_left = next_left - 1
        left_index, right_index = next_left, next_right
    end
    return last_left > 0 and left:sub(1, last_left) or ""
end

local function is_single_character(text)
    return utf_length(text) == 1
end

local function normalize_text_content(content)
    if content:sub(1, 3) == "\239\187\191" then
        content = content:sub(4)
    end
    return (content:gsub("\r\n", "\n"):gsub("\r", "\n"))
end

local function each_content_line(content, callback)
    -- Lua 5.5 makes the iterator's control variable read-only.
    for raw_line in content:gmatch("[^\n]+") do
        local line = raw_line:gsub("^%s+", ""):gsub("%s+$", "")
        if line ~= "" and line:sub(1, 1) ~= "#" then
            callback(line)
        end
    end
end

local function data_directories()
    local directories = {}
    if rime_api then
        if type(rime_api.get_user_data_dir) == "function" then
            local ok, path = pcall(rime_api.get_user_data_dir)
            if ok and type(path) == "string" and path ~= "" then
                directories[#directories + 1] = path
            end
        end
        if type(rime_api.get_shared_data_dir) == "function" then
            local ok, path = pcall(rime_api.get_shared_data_dir)
            if ok and type(path) == "string" and path ~= "" then
                directories[#directories + 1] = path
            end
        end
    end
    return directories
end

-- 数据文件覆盖钩子（M.set_data_file_override）：拼音反查引擎的第二实例把
-- tiger_sentence.codes.txt 换成 pinyin.qp.codes.txt，char_ranks/whitelist/
-- supplement 置 false 跳过（那些文件的语义绑定虎码）。值为 false 表示「不读」，
-- 字符串表示「读同名替代文件」（同一数据目录解析）。
local data_file_override = nil

local function read_data_file(name)
    local override = data_file_override and data_file_override[name]
    if override == false then return nil, nil end
    if override then name = override end
    for _, directory in ipairs(data_directories()) do
        local path = directory .. "/" .. name
        local ok, handle = pcall(io.open, path, "rb")
        if ok and handle then
            local content = handle:read("*a")
            handle:close()
            if content then
                return content, path
            end
        end
    end
    return nil, nil
end

local function parse_codes_content(content)
    local entries = {}
    local seen = {}
    each_content_line(normalize_text_content(content), function(line)
        local word, code, flag = line:match("^(%S+)%s+(%S+)%s*(%S*)")
        if word and code then
            code = code:lower()
            if code:match("^[a-z]+$") then
                local key = word .. "\0" .. code
                if not seen[key] then
                    seen[key] = true
                    entries[#entries + 1] = {
                        word = word,
                        code = code,
                        -- 第三列 A：简拼（首字母码），只允许整段匹配，
                        -- 不能作为长输入里的一个边（否则 fa+nc+ha 会组成「发内存哈」）。
                        abbrev = flag ~= "" and flag:lower() == "a",
                    }
                end
            end
        end
    end)
    return entries
end

local function parse_ranks_content(content)
    local ranks = {}
    local count = 0
    each_content_line(normalize_text_content(content), function(line)
        local character = character_at(line, 1)
        if character and ranks[character] == nil then
            count = count + 1
            ranks[character] = count
        end
    end)
    return ranks, count
end

local function parse_whitelist_content(content)
    local characters = {}
    each_content_line(normalize_text_content(content), function(line)
        local index = 1
        while index <= #line do
            local character
            character, index = character_at(line, index)
            characters[character] = true
        end
    end)
    return characters
end

local default_high_freq_limit = 1500
local active_allow_duplicate_single = true

local lexicon_state = {
    built = false,
    high_freq_limit = nil,
    auto_select_min_code_length = 3,
    -- 简拼（首字母码）能否作为长输入里的一个边：全拼反查要保留（fa+nc+ha），
    -- 双拼反查关闭（fjia 只应出 fancha 的音节组合）。
    allow_abbreviation_edges = true,
    strict_abbreviation = false, -- 双拼：连整段简拼也不出（全拼 false）
    auto_selection_generation = 0,
    codes = {},
    lengths = {},
    max_code_len = 1,
    proper_code_prefixes = {},
    character_ranks = nil,
    ranks_count = 0,
    unknown_character_rank = 20001,
    isolation_enabled = false,
    codes_path = nil,
    codes_entries = 0,
    codes_count = 0,
    ranks_path = nil,
    whitelist_path = nil,
    whitelist_count = 0,
    user_words = 0,
    user_version = 0,
    -- 自造词里被 Tab 纠错「降级」的组合：[编码][词] = true（见 supplement.refresh）
    user_demoted = nil,
    errors = {}
}

-- Port of SentenceLexiconIndex.Build: exact code table with line-order ranks,
-- per-character primary code (rank-1 spelling preferred, then shortest),
-- then the high-frequency optimal-code filter with the full-code whitelist.
local function build_lexicon_index(entries, character_ranks, high_freq_limit, whitelist)
    local exact = {}
    local codes_by_character = {}
    -- 自造词标记：造词条目要当「组句边」而不是「整段直配边」，
    -- 这样整句的 Tab 纠错学习才会把它纳入调频（见下面的 direct_edge）。
    local user_marks
    local abbrev_marks
    for index = 1, #entries do
        if entries[index].user then
            user_marks = user_marks or {}
            user_marks[entries[index].code .. "\0" .. entries[index].word] = true
        elseif entries[index].abbrev then
            abbrev_marks = abbrev_marks or {}
            abbrev_marks[entries[index].code .. "\0" .. entries[index].word] = true
        end
    end
    -- 自造词插在词典条目之前（行序 = rank），但不能因此改掉词典自己的 rank
    -- 和「最优码」判定，否则被自造词挤走的那个字/词会两处遭殃：
    --   ① 最优码过滤器（primary[字] == 编码）把单字判成「非常用码」→ 整条消失；
    --   ② rank 从 1 变 2，在多编码组句里因为「非首条词组不参与」被丢掉。
    -- 所以：dict_first 记住每个编码里第一条**词典**条目，供 primary 判定用；
    -- 单字的最优码表也只收词典条目（自造的单字由 whitelist 兜底，见 rebuild_lexicon）。
    local dict_first = {}
    for index = 1, #entries do
        local word, code = entries[index].word, entries[index].code
        if not entries[index].user and dict_first[code] == nil then
            dict_first[code] = word
        end
    end
    for index = 1, #entries do
        local word = entries[index].word
        local code = entries[index].code
        local texts = exact[code]
        if not texts then
            texts = {}
            exact[code] = texts
        end
        -- parse_codes_content already deduplicates (word, code), in source
        -- order. Don't scan the same candidate ranges a second time.
        texts[#texts + 1] = word
        if is_single_character(word) and not entries[index].user then
            local character_codes = codes_by_character[word]
            if not character_codes then
                character_codes = {}
                codes_by_character[word] = character_codes
            end
            character_codes[#character_codes + 1] = code
        end
    end

    local common = nil
    if character_ranks and high_freq_limit > 0 then
        common = {}
        -- parse_ranks_content assigns dense, unique 1-based source ranks.
        for character, rank in pairs(character_ranks) do
            if rank <= high_freq_limit then common[character] = true end
        end
    end

    local primary = {}
    for character, codes in pairs(codes_by_character) do
        local best_first, best_any
        for index = 1, #codes do
            local code = codes[index]
            if #code >= 2 then
                if not best_any or #code < #best_any then
                    best_any = code
                end
                if dict_first[code] == character then
                    if not best_first or #code < #best_first then
                        best_first = code
                    end
                end
            end
        end
        local chosen = best_first or best_any
        if chosen then
            primary[character] = chosen
        end
    end

    local optimal_input = {}
    for character, codes in pairs(codes_by_character) do
        local chosen
        for index = 1, #codes do
            local code = codes[index]
            if not chosen or #code < #chosen then
                chosen = code
            end
        end
        if chosen then
            optimal_input[character] = chosen
        end
    end

    local filtered = {}
    local length_values = {}
    local max_len = 1
    local prefixes = {}
    for code, texts in pairs(exact) do
        local allowed = {}
        local dict_rank = 0
        for index = 1, #texts do
            local text = texts[index]
            local is_user = user_marks and user_marks[code .. "\0" .. text] or nil
            -- 用户主动写入 custom_phrase.txt 的自造字/词不受常用字集过滤，也不受非主码限制。
            local visible = is_user or characters.allows(text)
            local rank
            if is_user then
                -- 自造词排在第一位，但不占用词典的序号：词典条目保持原有
                -- rank，原来的首选词才不会掉出「首条才参与组句」的那条路。
                rank = 1
            else
                if visible then dict_rank = dict_rank + 1 end
                rank = dict_rank
            end
            local allow_non_primary =
                #code == 1
                or not is_single_character(text)
                or not common
                or not common[text]
                or whitelist[text] == true
            if visible and (is_user or allow_non_primary or primary[text] == code) then
                allowed[#allowed + 1] = {
                    t = text,
                    r = rank,
                    user = is_user,
                    abbrev = abbrev_marks and abbrev_marks[code .. "\0" .. text] or nil,
                    optimal_single = optimal_input[text] == code,
                    -- Only the configured common, non-whitelisted characters
                    -- must use their shortest spelling for the whole-input bonus.
                    whole_single_reward_eligible = optimal_input[text] == code or
                        not (common and common[text] and whitelist[text] ~= true),
                    -- A sentence cannot use one-key character edges.  Keep a
                    -- second marker for the strongest legal per-character
                    -- spelling (rank-1 preferred, then shortest).  This is
                    -- P(code|character) evidence, independent of the LM.
                    primary_single = primary[text] == code
                }
            end
        end
        if #allowed > 0 then
            filtered[code] = allowed
            length_values[#code] = true
            if #code > max_len then
                max_len = #code
            end
            for length = 1, #code - 1 do
                prefixes[code:sub(1, length)] = true
            end
        end
    end

    local lengths = {}
    for value in pairs(length_values) do
        lengths[#lengths + 1] = value
    end
    table.sort(lengths)

    return {
        codes = filtered,
        lengths = lengths,
        max_code_len = max_len,
        proper_code_prefixes = prefixes
    }
end

local isolation_cache = {}
local isolation_cache_keys = {}
local isolation_cache_next = 1

local function rebuild_lexicon(limit)
    -- 原型：拼音反查实例可改用分页索引（不把 43 万条建成 Lua 小表）。
    -- 见 lua/tiger_sentence_pinyin_index.lua 与 tools/build_pinyin_codes_index.py。
    local override = data_file_override and data_file_override.__pinyin_index__
    if override then
        local cache, order, count = {}, {}, 0
        local function fetch(code)
            local hit = cache[code]
            if hit ~= nil then return hit or nil end
            local raw = override.lookup(code)
            local allowed, rank = nil, 0
            if raw then
                for i = 1, #raw do
                    local entry = raw[i]
                    if characters.allows(entry.t) then
                        rank = rank + 1
                        allowed = allowed or {}
                        allowed[rank] = {
                            t = entry.t, r = rank, user = false,
                            abbrev = entry.abbrev,
                            optimal_single = entry.optimal,
                            whole_single_reward_eligible = true,
                            primary_single = entry.primary
                        }
                    end
                end
            end
            local result = allowed or false
            cache[code] = result
            count = count + 1
            order[count] = code
            if count > 4096 then cache, order, count = {}, {}, 0 end
            return result or nil
        end
        local codes = setmetatable({}, { __index = function(_, code) return fetch(code) end })
        local prefixes = setmetatable({}, {
            __index = function(_, tail) return override.has_prefix(tail) end
        })
        lexicon_state.built = true
        lexicon_state.character_revision = characters.revision
        lexicon_state.high_freq_limit = limit
        lexicon_state.codes = codes
        lexicon_state.lengths = override.lengths
        lexicon_state.max_code_len = override.max_code_len
        lexicon_state.proper_code_prefixes = prefixes
        lexicon_state.character_ranks = nil
        lexicon_state.ranks_count = 0
        lexicon_state.unknown_character_rank = 20001
        lexicon_state.isolation_enabled = false
        lexicon_state.codes_path = override.path
        lexicon_state.codes_entries = override.entry_count
        lexicon_state.user_words = 0
        lexicon_state.user_version = zaoci_bridge.version()
        if lexicon_state.refresh_supplement then
            lexicon_state.refresh_supplement()
        end
        lexicon_state.codes_count = override.code_count
        lexicon_state.ranks_path = nil
        lexicon_state.whitelist_path = nil
        lexicon_state.whitelist_count = 0
        lexicon_state.errors = {}
        lexicon_state.learning_rules = ""
        clear_model_dependent_caches()
        return
    end
    local errors = {}
    local entries = {}
    local codes_content, codes_path = read_data_file("tiger_sentence.codes.txt")
    if codes_content then
        entries = parse_codes_content(codes_content)
    else
        errors[#errors + 1] = "missing tiger_sentence.codes.txt"
    end

    local character_ranks = nil
    local ranks_count = 0
    local ranks_content, ranks_path = read_data_file("tiger_sentence.char_ranks.txt")
    if ranks_content then
        character_ranks, ranks_count = parse_ranks_content(ranks_content)
        if ranks_count == 0 then
            character_ranks = nil
        end
    end

    local whitelist = {}
    local whitelist_count = 0
    local whitelist_content, whitelist_path =
        read_data_file("tiger_sentence.full_code_whitelist.txt")
    if whitelist_content then
        whitelist = parse_whitelist_content(whitelist_content)
    end

    -- 用户自造词（`` ` `` 造词）并入词库：放在词典条目之前（行序 = rank，越前越优），
    -- 这样整句搜句时也能把自造词当成一段用。单字还要补进白名单，否则会被
    -- 「高频字最优码」规则过滤掉。
    local user_entries = zaoci_bridge.entries()
    local user_word_count = 0
    if user_entries and #user_entries > 0 then
        local seen = {}
        for i = 1, #entries do
            seen[entries[i].word .. "\0" .. entries[i].code] = true
        end
        local merged = {}
        for i = 1, #user_entries do
            local word, code = user_entries[i].word, user_entries[i].code
            if type(word) == "string" and type(code) == "string" and word ~= "" and
                code:match("^[a-z]+$") and not seen[word .. "\0" .. code] then
                seen[word .. "\0" .. code] = true
                merged[#merged + 1] = { word = word, code = code, user = true }
                if is_single_character(word) then whitelist[word] = true end
                user_word_count = user_word_count + 1
            end
        end
        if user_word_count > 0 then
            for i = 1, #entries do
                merged[#merged + 1] = entries[i]
            end
            entries = merged
        end
    end

    for _ in pairs(whitelist) do
        whitelist_count = whitelist_count + 1
    end

    local index = build_lexicon_index(entries, character_ranks, limit, whitelist)
    lexicon_state.built = true
    lexicon_state.character_revision = characters.revision
    lexicon_state.high_freq_limit = limit
    lexicon_state.codes = index.codes
    lexicon_state.lengths = index.lengths
    lexicon_state.max_code_len = index.max_code_len
    lexicon_state.proper_code_prefixes = index.proper_code_prefixes
    lexicon_state.rare_codes_count = 0
    lexicon_state.rare_entries_count = 0
    -- 全字集模式下按需挂载生僻字分页索引（models/tiger_rare.{idx,dat,pool}）：
    -- 仅在 characters.mode == "full" 且非拼音覆盖实例时启用，常用字集模式零开销。
    if characters.mode == "full" and data_file_override == nil then
        local rare_handle
        for _, directory in ipairs(data_directories()) do
            local idx_path = directory .. "/models/tiger_rare.idx"
            local cached = lexicon_state._rare_index_by_path and lexicon_state._rare_index_by_path[idx_path]
            if cached ~= nil then
                if cached then rare_handle = cached; break end
            else
                local dat_path = directory .. "/models/tiger_rare.dat"
                local pool_path = directory .. "/models/tiger_rare.pool"
                local ok_mod, paged_mod = pcall(require, "tiger_sentence_pinyin_index")
                local opened = ok_mod and paged_mod and paged_mod.open(idx_path, dat_path, pool_path) or false
                lexicon_state._rare_index_by_path = lexicon_state._rare_index_by_path or {}
                lexicon_state._rare_index_by_path[idx_path] = opened
                if opened then rare_handle = opened; break end
            end
        end
        if rare_handle then
            local base_codes = index.codes
            local base_prefixes = index.proper_code_prefixes
            local overlay_codes = {}
            local rare_cache, rare_count = {}, 0
            local function lookup_merged(code)
                local ov = overlay_codes[code]
                if ov ~= nil then return ov or nil end
                local hit = rare_cache[code]
                if hit ~= nil then return hit or nil end
                local base = base_codes[code]
                local raw = rare_handle.lookup(code)
                local result
                if not raw then
                    result = base or false
                elseif not base then
                    local merged = {}
                    for i = 1, #raw do
                        local entry = raw[i]
                        merged[i] = {
                            t = entry.t,
                            r = i,
                            user = false,
                            abbrev = entry.abbrev,
                            optimal_single = entry.optimal,
                            whole_single_reward_eligible = true,
                            primary_single = entry.primary,
                        }
                    end
                    result = merged
                else
                    local merged, seen, max_rank = {}, {}, 0
                    for i = 1, #base do
                        local e = base[i]
                        merged[i] = e
                        seen[e.t] = true
                        if not e.user and e.r and e.r > max_rank then max_rank = e.r end
                    end
                    local rank = max_rank
                    for i = 1, #raw do
                        local entry = raw[i]
                        if not seen[entry.t] then
                            seen[entry.t] = true
                            rank = rank + 1
                            merged[#merged + 1] = {
                                t = entry.t,
                                r = rank,
                                user = false,
                                abbrev = entry.abbrev,
                                optimal_single = entry.optimal,
                                whole_single_reward_eligible = true,
                                primary_single = entry.primary,
                            }
                        end
                    end
                    result = merged
                end
                rare_cache[code] = result
                rare_count = rare_count + 1
                if rare_count > 4096 then rare_cache, rare_count = {}, 0 end
                return result or nil
            end
            lexicon_state.codes = setmetatable({}, {
                __index = function(_, code) return lookup_merged(code) end,
                __newindex = function(_, code, value)
                    if value == nil then
                        overlay_codes[code] = nil
                    else
                        overlay_codes[code] = value
                    end
                    rare_cache[code] = nil
                end,
            })
            lexicon_state.proper_code_prefixes = setmetatable({}, {
                __index = function(_, tail)
                    if base_prefixes[tail] then return true end
                    return rare_handle.has_prefix(tail) or nil
                end,
            })
            -- 合并长度集合（防将来有 >4 码生僻字）
            local len_set = {}
            local merged_lengths = {}
            for _, l in ipairs(index.lengths) do
                if not len_set[l] then len_set[l] = true; merged_lengths[#merged_lengths + 1] = l end
            end
            for _, l in ipairs(rare_handle.lengths or {}) do
                if not len_set[l] then len_set[l] = true; merged_lengths[#merged_lengths + 1] = l end
            end
            table.sort(merged_lengths)
            lexicon_state.lengths = merged_lengths
            if rare_handle.max_code_len and rare_handle.max_code_len > lexicon_state.max_code_len then
                lexicon_state.max_code_len = rare_handle.max_code_len
            end
            lexicon_state.rare_codes_count = rare_handle.code_count or 0
            lexicon_state.rare_entries_count = rare_handle.entry_count or 0
        end
    end
    lexicon_state.character_ranks = character_ranks
    lexicon_state.ranks_count = ranks_count
    lexicon_state.unknown_character_rank = ranks_count > 0 and ranks_count + 1 or 20001
    lexicon_state.isolation_enabled = character_ranks ~= nil
    lexicon_state.codes_path = codes_path
    lexicon_state.codes_entries = #entries
    lexicon_state.user_words = user_word_count
    lexicon_state.user_version = zaoci_bridge.version()
    -- supplement 在本文件靠后定义，用延迟绑定的钩子刷新（见 supplement.refresh）
    if lexicon_state.refresh_supplement then
        lexicon_state.refresh_supplement()
    end
    lexicon_state.codes_count = 0
    for _ in pairs(index.codes) do
        lexicon_state.codes_count = lexicon_state.codes_count + 1
    end
    lexicon_state.ranks_path = ranks_path
    lexicon_state.whitelist_path = whitelist_path
    lexicon_state.whitelist_count = whitelist_count
    lexicon_state.errors = errors
    lexicon_state.learning_rules = learning.hash((codes_content or "") .. "\0" ..
        (ranks_content or "") .. "\0" .. (whitelist_content or ""))

    clear_model_dependent_caches()
end

local function configured_high_freq_limit(env)
    -- Schema configuration: absent/unreadable/non-numeric values use the
    -- default; explicit zero and negative values disable the restriction.
    local schema = env and env.engine and env.engine.schema
    local config = schema and schema.config
    if not config then
        return nil
    end
    local ok, value = pcall(function()
        return config:get_int("tiger_sentence/high_freq_limit")
    end)
    if not ok or type(value) ~= "number" then
        -- Absent or unreadable: keep the default. An explicit 0 in the
        -- schema still disables the optimal-code restriction.
        return nil
    end
    if value < 0 then
        return 0
    end
    return math.floor(value)
end

-- This controls implicit selection on composed edges, not menu visibility.
-- A schema-less decoder borrows the active setting just like high_freq_limit.
function lexicon_state.apply_auto_select_min_code_length(value)
    if type(value) ~= "number" or value ~= value then value = 3 end
    value = math.max(0, math.min(128, math.floor(value)))
    if value ~= lexicon_state.auto_select_min_code_length then
        lexicon_state.auto_select_min_code_length = value
        active_allow_duplicate_single = value > 0
        lexicon_state.auto_selection_generation = lexicon_state.auto_selection_generation + 1
        if reset_decode_cache then reset_decode_cache() end
    end
    return value
end

function lexicon_state.configure_auto_select_min_code_length(env)
    local schema = env and env.engine and env.engine.schema
    local config = schema and schema.config
    local ok, value = pcall(function()
        return config:get_int("tiger_sentence/auto_select_min_code_length")
    end)
    return lexicon_state.apply_auto_select_min_code_length(ok and value or nil)
end

local function ensure_lexicon(env)
    if env and env.engine and env.engine.context then characters.activate(env.engine.context) end
    local schema = env and env.engine and env.engine.schema
    -- Decoder/diagnostic calls have no schema: they borrow the active index,
    -- never select a default schema or change its configured limit. This also
    -- avoids rebuilding (and clearing decode caches) inside a frontend call.
    if not schema then
        if not lexicon_state.built or lexicon_state.character_revision ~= characters.revision then
            rebuild_lexicon(default_high_freq_limit)
        end
        return lexicon_state
    end

    lexicon_state.configure_auto_select_min_code_length(env)

    -- Only an actual schema-bearing entry point resolves configuration.
    -- Missing/unreadable keys use this schema's default, not the previous
    -- schema's value. Compare effective limits, not schema identities: two
    -- schemas with the same limit can safely share the immutable index.
    local limit = configured_high_freq_limit(env)
    if limit == nil then limit = default_high_freq_limit end
    if not lexicon_state.built or limit ~= lexicon_state.high_freq_limit or
        lexicon_state.character_revision ~= characters.revision or
        zaoci_bridge.version() ~= lexicon_state.user_version then
        rebuild_lexicon(limit)
    end
    return lexicon_state
end

-- 原生路径只需 high_freq_limit 与 learning_rules 对齐自学习 mode 键，
-- 不构建 14 万行 Lua 词库（避免 Squirrel 1.1.2 大 Lua 堆导致每键 GC 飙升）。
function lexicon_state.ensure_metadata(env)
    if lexicon_state.built then return lexicon_state end
    if lexicon_state.high_freq_limit == nil then
        local limit = configured_high_freq_limit(env)
        lexicon_state.high_freq_limit = limit == nil and default_high_freq_limit or limit
    end
    if lexicon_state.learning_rules == nil then
        local c = read_data_file("tiger_sentence.codes.txt") or ""
        local r = read_data_file("tiger_sentence.char_ranks.txt") or ""
        local w = read_data_file("tiger_sentence.full_code_whitelist.txt") or ""
        local data = c .. "\0" .. r .. "\0" .. w
        -- 旧版插件没有此入口。自学习文件沿用原有的 16 位规则标识。
        if type(tiger_native_learning_hash) == "function" then
            local ok, id = pcall(tiger_native_learning_hash, data)
            if ok and type(id) == "string" and #id == 16 and id:match("^[0-9a-f]+$") then
                lexicon_state.learning_rules = id
            end
        end
        if not lexicon_state.learning_rules then
            lexicon_state.learning_rules = learning.hash(data)
        end
    end
    return lexicon_state
end

local function data_status()
    return {
        built = lexicon_state.built,
        high_freq_limit = lexicon_state.high_freq_limit,
        auto_select_min_code_length = lexicon_state.auto_select_min_code_length,
        codes_path = lexicon_state.codes_path,
        codes_entries = lexicon_state.codes_entries,
        codes_count = lexicon_state.codes_count,
        user_words = lexicon_state.user_words,
        ranks_path = lexicon_state.ranks_path,
        ranks_count = lexicon_state.ranks_count,
        isolation_enabled = lexicon_state.isolation_enabled,
        whitelist_path = lexicon_state.whitelist_path,
        whitelist_count = lexicon_state.whitelist_count,
        errors = lexicon_state.errors
    }
end

local kn_reader = require("tiger_sentence_ngram").new(performance)

local function file_exists(path)
    local file = io.open(path, "rb")
    if not file then return false end
    file:close()
    return true
end

-- Per-schema supplemental phrase rewards for TigerClaw sentence decoding.
local supplement = {}

local file_name = "tiger_sentence.supplement.txt"
local baseline_reward = 9.0
local weight_scale = 2.0
local baseline_weight = 1000.0
local maximum_reward = 16.0

local function reward_for_weight(weight)
    local bounded = math.max(1, math.min(1000000000, weight))
    local reward = baseline_reward + weight_scale * math.log(bounded / baseline_weight)
    return math.max(0.0, math.min(maximum_reward, reward))
end

local function empty_matcher(path, load_error)
    return {
        nodes = { { transitions = {}, failure = 1, reward = 0.0 } },
        path = path,
        count = 0,
        error = load_error
    }
end

function supplement.build(entries, path)
    local nodes = { { transitions = {}, failure = 1, reward = 0.0 } }
    local count, known = 0, {}
    for text, weight in pairs(entries or {}) do
        if text ~= "" then known[text] = true end
        local reward = reward_for_weight(weight)
        if text ~= "" and reward > 0.0 then
            local state = 1
            local chars = utf_chars(text)
            for i = 1, #chars do
                local next_state = nodes[state].transitions[chars[i]]
                if not next_state then
                    next_state = #nodes + 1
                    nodes[state].transitions[chars[i]] = next_state
                    nodes[next_state] = { transitions = {}, failure = 1, reward = 0.0 }
                end
                state = next_state
            end
            nodes[state].reward = math.max(nodes[state].reward, reward)
            count = count + 1
        end
    end

    if count == 0 then
        local empty = empty_matcher(path, nil); empty.known = known; return empty
    end

    local queue = {}
    local head = 1
    for _, child in pairs(nodes[1].transitions) do
        nodes[child].failure = 1
        queue[#queue + 1] = child
    end
    while head <= #queue do
        local current = queue[head]
        head = head + 1
        for ch, child in pairs(nodes[current].transitions) do
            local fallback = nodes[current].failure
            while fallback ~= 1 and not nodes[fallback].transitions[ch] do
                fallback = nodes[fallback].failure
            end
            local failure_target = nodes[fallback].transitions[ch]
            if failure_target and failure_target ~= child then
                nodes[child].failure = failure_target
            else
                nodes[child].failure = 1
            end
            nodes[child].reward = math.max(
                nodes[child].reward,
                nodes[nodes[child].failure].reward)
            queue[#queue + 1] = child
        end
    end
    return { nodes = nodes, path = path, count = count, error = nil, known = known }
end

function supplement.load_file(path)
    local handle, open_error = io.open(path, "rb")
    if not handle then
        return empty_matcher(path, open_error)
    end
    local content = handle:read("*a") or ""
    handle:close()
    content = content:gsub("^\239\187\191", "")

    local entries = {}
    for raw_line in (content .. "\n"):gmatch("(.-)\r?\n") do
        local line = raw_line:match("^%s*(.-)%s*$") or ""
        if line ~= "" and line:sub(1, 1) ~= "#" then
            local text, rest = line:match("^(%S+)%s*(.-)$")
            local weight = 1000
            if rest and rest ~= "" then
                if not rest:match("^%d+$") then
                    text = nil
                else
                    weight = tonumber(rest)
                    if not weight or weight <= 0 then text = nil end
                end
            end
            if text then entries[text] = weight end
        end
    end
    return supplement.build(entries, path)
end

local function join_path(directory, name)
    if directory:sub(-1) == "/" or directory:sub(-1) == "\\" then
        return directory .. name
    end
    return directory .. "/" .. name
end

function supplement.default_path()
    if not rime_api or type(rime_api.get_user_data_dir) ~= "function" then
        return nil
    end
    local ok, directory = pcall(rime_api.get_user_data_dir)
    if not ok or type(directory) ~= "string" or directory == "" then
        return nil
    end
    return join_path(directory, file_name)
end

function supplement.load_default()
    local path = supplement.default_path()
    if not path then return empty_matcher(nil, nil) end
    local matcher = supplement.load_file(path)
    -- A missing optional file is normal; only report malformed/unreadable files
    -- after the path has actually resolved in a Rime frontend.
    return matcher
end

function supplement.advance(matcher, state, ch)
    if not matcher or matcher.count == 0 or not ch or ch == "" then
        return 1, 0.0
    end
    local nodes = matcher.nodes
    local current = type(state) == "number" and nodes[state] and state or 1
    while current ~= 1 and not nodes[current].transitions[ch] do
        current = nodes[current].failure
    end
    current = nodes[current].transitions[ch] or 1
    return current, nodes[current].reward
end

supplement.file_name = file_name
supplement.reward_for_weight = reward_for_weight
-- 自造词的优先加权：等价于旧「加权表里写 2000」的奖励值（补全表默认 1000）。
supplement.user_word_reward = reward_for_weight(2000.0)

local correction = require("tiger_sentence_correction")
local beam_width = 200
-- A 200-wide beam protects ambiguity near the start of a sentence. Once a
-- long composition already has substantial left context, retaining all 200
-- states makes random/low-confidence input slower on every following key and
-- lets synchronous Rime translations queue behind physical input. Bound only
-- the long tail; deriving the limit from the lattice position keeps full and
-- incremental decoding identical.
local long_input_full_beam_length = 24
local long_input_beam_width = 48
local candidate_limit = 20
local max_raw_length = 128
local rank_penalty = 0.03
local emitted_character_reward = 2.0
local whole_input_single_character_reward = 5.0
-- Shape-code evidence is deliberately excluded from confidence mass and Beam
-- pruning; it must not by itself make early commit look calibrated.
local isolation_threshold = 3000
local isolation_lambda = 2.0
local ranking_prior = {
    -- Shape and lexical evidence are excluded from confidence mass.  The word
    -- filter also reranks only Top-5, so neither heuristic can manufacture
    -- early-commit confidence or introduce a candidate that the LM missed.
    canonical_code_reward = 0.0,
    lexical_prior_weight = 0.1,
    lexical_candidate_limit = 5,
    -- A full four-key spelling is strong enough to protect an otherwise
    -- isolated rare character; shorter spellings retain the legacy penalty.
    canonical_isolation_factor = 0.0,
    canonical_isolation_min_code_length = 4,
    lexical = require("tiger_sentence_lexical")
}
local early_commit_minimum_share = 0.99
-- Strong classification stays model-only even when personalization raises the
-- ordinary multi-generation share.
local early_commit_strong_share = 0.999
local early_commit_closed_boundary_share = 0.99999
local early_commit_required_evidence = 3
local early_commit_required_strong = 2
local early_commit_maximum_neutral_gap = 3
local early_commit_retained_raw_length = 3
ranking_prior.supplement_early_commit_scale = 0.05
ranking_prior.supplement_early_commit_cap = 0.75
ranking_prior.personalized_early_commit_cap = 0.80
ranking_prior.empty_code_strong_share = 0.99999
function ranking_prior.supplement_early_commit_contribution(score)
    return math.min(ranking_prior.supplement_early_commit_cap,
        math.max(0, score or 0) * ranking_prior.supplement_early_commit_scale)
end
function ranking_prior.early_confidence(candidate)
    return candidate.early_commit_confidence_score or candidate.confidence_score or candidate.score
end
local BOS = kn_reader.BOS
local EOS = kn_reader.EOS
local kn_model = false
local kn_load_error = nil
local model_generation = 0
local model_failure = {} -- Only model-operation failures may trigger decode retry.

local function call_model(model, operation, ...)
    local ok, value, v2, v3, v4, v5, v6 = pcall(model[operation], ...)
    if ok and ((operation ~= "logp" and operation ~= "step") or
        (type(value) == "number" and value == value and math.abs(value) < math.huge)) then
        return value, v2, v3, v4, v5, v6
    end
    model_failure.reason = ok and "non-finite model probability" or tostring(value)
    error(model_failure, 0)
end

local function close_model()
    local previous = kn_model
    kn_model = nil
    if previous and previous.close then pcall(previous.close) end
end
-- Test/frontend hook: force-disable the n-gram model so the no-model
-- fallback ordering can be exercised deterministically.
local model_disabled = false
local supplement_matcher = supplement.load_default()
local has_supplements = (supplement_matcher.count or 0) > 0

-- 自造词的优先加权只在「造词时用的那条编码」的边上生效（见 expand_range）。
-- 以前是并进文本级加权表（按词生效），结果同一个词的两条造词记录会互相带加权：
-- uawl 被 Tab 纠错降级了，uawh 那条又把 2000 加回来，纠错等于没生效。
-- 现在改成按编码判定：某个编码下学到的首选不是这个词，就撤掉这条边上的加权，
-- 名次交给学习结果 —— 自造词因此和普通候选一样能被 Tab 选重调频；之后重新选中
-- 它，学习里它又成为该编码的首选，加权自动恢复。
function supplement.demoted(code, word)
    local index = learning_index
    if not index or not index.partitions or type(code) ~= "string" or code == "" then
        return false
    end
    local partition = index.partitions[code]
    if not partition then return false end
    for _, group in pairs(partition) do
        if group.mode == learning_mode then
            local best, best_weight = nil, 0
            for text, choice in pairs(group.choices or {}) do
                local weight = choice.weight or 0
                if weight > best_weight or (weight == best_weight and text == word) then
                    best, best_weight = text, weight
                end
            end
            if best and best ~= word then return true end
        end
    end
    return false
end

function supplement.refresh()
    local demoted = {}
    local entries = zaoci_bridge.entries()
    if entries then
        for i = 1, #entries do
            local word, code = entries[i].word, entries[i].code
            if type(word) == "string" and word ~= "" and type(code) == "string" and
                code ~= "" and supplement.demoted(code, word) then
                local bucket = demoted[code]
                if not bucket then bucket = {}; demoted[code] = bucket end
                bucket[word] = true
            end
        end
    end
    lexicon_state.user_demoted = demoted
    supplement_matcher = supplement.load_default()
    has_supplements = (supplement_matcher.count or 0) > 0
end
lexicon_state.refresh_supplement = supplement.refresh
do
    local paths = {}
    for _, directory in ipairs(data_directories()) do
        -- librime cleanup_trash moves top-level *.bin files during deployment.
        paths[#paths + 1] = join_path(directory, "models/tiger_sentence.lexical.bin")
        -- Compatibility with older packs; new packs only ship models/.
        paths[#paths + 1] = join_path(directory, "tiger_sentence.lexical.bin")
    end
    ranking_prior.lexical_model, ranking_prior.lexical_load_error =
        ranking_prior.lexical.load_first(paths)
end

local logp_cache_limit = 32768
local logp_cache = {}
local logp_cache_keys = {}
local logp_cache_next = 1
local observed_cache_limit = 32768
local observed_cache = {}
local observed_cache_keys = {}
local observed_cache_next = 1
local aggregate_during_expansion_threshold = 128
local decode_cache = {
    raw = nil,
    states = nil,
    result = nil,
    includes_early_commit = false,
    required_text_prefix = "",
    allow_duplicate = true,
    allow_short_key = ""
}
-- 虎码 + 拼音混输：拼音块前若是单字母简码（我 t / 的 u / 是 o / 不 c …），
-- 允许它作为 1 字母分段参与组句。位置以 0 为起点，只在 decode_with_overlay
-- 期间生效；普通虎码解码仍然拒绝 1 字母分段（否则 wo 会被拆成 得+是）。
-- 主 chunk 的 local 已到上限（200），这里挂在 lexicon_state 上，不新增 local。
local state_separator = "\31"
local locked_decode_cache = {}

local function beam_limit_at(raw_length)
    if raw_length > long_input_full_beam_length then
        return long_input_beam_width
    end
    return beam_width
end

local function clear_lookup_caches()
    -- Removing entries does not shrink Lua table capacity. Replace the tables
    -- so memory-pressure/model-reset paths can actually release their storage.
    logp_cache, logp_cache_keys, logp_cache_next = {}, {}, 1
    observed_cache, observed_cache_keys, observed_cache_next = {}, {}, 1
    isolation_cache, isolation_cache_keys, isolation_cache_next = {}, {}, 1
end

clear_model_dependent_caches = function()
    clear_lookup_caches()
    if reset_decode_cache then
        reset_decode_cache()
    end
end

-- Profiles change memoization capacity only. They never change the Beam,
-- scoring policy, candidate pool, learning epoch, or a live composition.
local memory_profiles = {
    balanced = {page_bytes=8*1024*1024, context_entries=16384, bigram_entries=8192,
        index_pages=64, logp_entries=32768, observed_entries=32768, isolation_entries=8192},
    compact = {page_bytes=2*1024*1024, context_entries=4096, bigram_entries=2048,
        index_pages=16, logp_entries=8192, observed_entries=4096, isolation_entries=2048}
}
local active_memory_profile = "balanced"
local function set_memory_profile(name)
    if name == nil then return false end
    local limits = memory_profiles[name]
    if not limits then return false end
    if name == active_memory_profile then return true end
    active_memory_profile = name
    logp_cache_limit, observed_cache_limit = limits.logp_entries, limits.observed_entries
    ISOLATION_CACHE_ENTRIES = limits.isolation_entries
    clear_lookup_caches()
    if kn_model and kn_model.configure_cache then kn_model.configure_cache(limits) end
    return true
end
local function configure_memory(env)
    local schema = env and env.engine and env.engine.schema
    -- Like high_freq_limit, a schema-less decoder call must not reset an
    -- explicit frontend profile. Only actual schema entries select defaults.
    if not env or not schema then return end
    local ok, name = pcall(function()
        return schema.config:get_string("tiger_sentence/memory_profile")
    end)
    if not ok or not memory_profiles[name] then name = "balanced" end
    set_memory_profile(name)
end

-- Only committed-prefix state must be visible to both the processor and
-- translator. Keep per-key confidence state on the processor environment so
-- it does not emit a Rime property update (and a redundant UI refresh) for
-- every physical key. The old properties are cleared once for live migration.
local state_keys = {
    buffered = "tiger_sentence_buffered_text",
    locks = "tiger_sentence_locks",
    committed = "tiger_sentence_committed",
    -- Read once during migration from the old two-property format.
    committed_text = "tiger_sentence_committed_text",
    committed_raw = "tiger_sentence_committed_raw",
    -- Cleared once during migration from the old proposal-history format.
    confidence = "tiger_sentence_confidence",
    proposal = "tiger_sentence_proposal",
    stable = "tiger_sentence_stable",
    evidence_raw = "tiger_sentence_evidence_raw"
}

local function fresh_transient_state()
    return {
        trackers = {},
        last_seen_raw = "",
        last_auto_commit_raw_length = 0,
        suspended = false,
        empty_code_pending = nil,
        continuation_after_auto_commit = false,
        model_generation = model_generation,
        character_revision = characters.revision,
        auto_selection_generation = lexicon_state.auto_selection_generation
    }
end

local function transient_state(context, env)
    if not env then
        return fresh_transient_state()
    end
    if not env._tiger_sentence_transient then
        -- The old single-proposal history cannot be migrated into
        -- independent (text, raw boundary) trackers; start clean.
        env._tiger_sentence_transient = fresh_transient_state()
    end
    return env._tiger_sentence_transient
end

local function set_property_if_changed(context, key, value)
    value = value or ""
    if (context:get_property(key) or "") ~= value then
        context:set_property(key, value)
    end
end

local function parse_committed_property(value)
    local separator = (value or ""):find("\t", 1, true)
    if not separator then
        return "", ""
    end
    return value:sub(1, separator - 1), value:sub(separator + 1)
end

-- Length framing keeps arbitrary candidate text intact and shares locks with
-- the translator's separate environment without retaining model objects.
local last_lock_data, last_lock_fields = "", {}
local function read_locks(context)
    local data = context:get_property(state_keys.locks) or ""
    if data == last_lock_data then
        -- Callers append/remove locks. Share only immutable entries, never the
        -- mutable list, between processor/translator or different contexts.
        local result = {}
        for i = 1, #last_lock_fields do result[i] = last_lock_fields[i] end
        return result
    end
    local fields, offset = {}, 1
    while offset <= #data do
        local colon = data:find(":", offset, true)
        local length = colon and tonumber(data:sub(offset, colon - 1))
        if not length or length < 0 or colon + length > #data then return {} end
        fields[#fields + 1] = data:sub(colon + 1, colon + length)
        offset = colon + length + 1
    end
    local locks = {}
    for i = 1, #fields - 2, 3 do
        locks[#locks + 1] = { raw = fields[i], text = fields[i + 1], boundaries = fields[i + 2] }
    end
    last_lock_data, last_lock_fields = data, {}
    for i = 1, #locks do last_lock_fields[i] = locks[i] end
    return locks
end

local function save_locks(context, locks)
    local fields = {}
    for _, lock in ipairs(locks or {}) do
        for _, field in ipairs({lock.raw, lock.text, lock.boundaries}) do
            fields[#fields + 1] = tostring(#field) .. ":" .. field
        end
    end
    set_property_if_changed(context, state_keys.locks, table.concat(fields))
end

local function active_lock(state)
    return state.locks and state.locks[#state.locks]
end

local function synchronize_model_state(state)
    if state.character_revision == characters.revision and state.model_generation == model_generation and
        state.auto_selection_generation == lexicon_state.auto_selection_generation then return false end
    state.selection_explicit, state.first_choice_eligible, state.tab_pending = false, false, false
    state.character_revision = characters.revision
    state.model_generation = model_generation
    state.auto_selection_generation = lexicon_state.auto_selection_generation
    state.trackers = {}
    state.last_seen_raw = ""
    state.empty_code_pending = nil
    return true
end

local function sentence_state(context, env)
    local transient = transient_state(context, env)
    local combined = context:get_property(state_keys.committed) or ""
    local committed_raw, committed_text = parse_committed_property(combined)
    if combined == "" then
        -- One-time migration from the old two-property format.
        local old_raw = context:get_property(state_keys.committed_raw) or ""
        local old_text = context:get_property(state_keys.committed_text) or ""
        if old_raw ~= "" or old_text ~= "" then
            committed_raw, committed_text = old_raw, old_text
            set_property_if_changed(context, state_keys.committed,
                old_raw .. "\t" .. old_text)
            set_property_if_changed(context, state_keys.committed_raw, "")
            set_property_if_changed(context, state_keys.committed_text, "")
        end
    end
    synchronize_model_state(transient)
    transient.committed_text = committed_text
    transient.committed_raw = committed_raw
    transient.buffered_text = context:get_property(state_keys.buffered) or ""
    transient.locks = read_locks(context)
    transient.trackers = transient.trackers or {}
    transient.last_seen_raw = transient.last_seen_raw or ""
    transient.last_auto_commit_raw_length = transient.last_auto_commit_raw_length or 0
    transient.suspended = transient.suspended or false
    transient.continuation_after_auto_commit =
        transient.continuation_after_auto_commit or false
    return transient
end

local function save_transient_state(context, state, env)
    if env then
        env._tiger_sentence_transient = state
    end
    if env and not env._tiger_sentence_legacy_cleared then
        set_property_if_changed(context, state_keys.confidence, "")
        set_property_if_changed(context, state_keys.proposal, "")
        set_property_if_changed(context, state_keys.stable, "")
        set_property_if_changed(context, state_keys.evidence_raw, "")
        env._tiger_sentence_legacy_cleared = true
    end
end

local function save_sentence_state(context, state, env)
    set_property_if_changed(context, state_keys.buffered, state.buffered_text or "")
    save_locks(context, state.locks)
    set_property_if_changed(context, state_keys.committed,
        (state.committed_raw or "") .. "\t" .. (state.committed_text or ""))
    save_transient_state(context, state, env)
end

local function reset_sentence_state(context, env, continuation_after_auto_commit)
    backspace.reset(context, env)
    finish_performance_sample()
    local transient = fresh_transient_state()
    transient.continuation_after_auto_commit = continuation_after_auto_commit or false
    save_sentence_state(context, {
        committed_text = "",
        committed_raw = "",
        trackers = transient.trackers,
        last_seen_raw = transient.last_seen_raw,
        last_auto_commit_raw_length = transient.last_auto_commit_raw_length,
        suspended = transient.suspended,
        empty_code_pending = transient.empty_code_pending,
        continuation_after_auto_commit = transient.continuation_after_auto_commit
    }, env)
end

local function ensure_kn()
    if model_disabled then
        return nil
    end
    if kn_model ~= false then
        return kn_model
    end
    kn_model, kn_load_error = kn_reader.try_load(memory_profiles[active_memory_profile])
    kn_model = kn_model or nil
    return kn_model
end

local function model_status()
    local model = ensure_kn()
    if model then
        return {
            loaded = true,
            path = model.path,
            format = model.format,
            bytes = model.bytes,
            error = nil
        }
    end
    return {
        loaded = false,
        path = nil,
        format = nil,
        bytes = 0,
        error = kn_load_error
    }
end

local function logp(prev2, prev1, target)
    local key = prev2 .. "\0" .. prev1 .. "\0" .. target
    local cached = logp_cache[key]
    if cached ~= nil then
        return cached
    end
    local model = ensure_kn()
    local value = 0
    if model then
        value = call_model(model, "logp", prev2, prev1, target)
    end
    local old_key = logp_cache_keys[logp_cache_next]
    if old_key then
        logp_cache[old_key] = nil
    end
    logp_cache[key] = value
    logp_cache_keys[logp_cache_next] = key
    logp_cache_next = logp_cache_next % logp_cache_limit + 1
    return value
end

function ranking_prior.begin_search_history()
    local model = ensure_kn()
    if model and model.step then
        return model.bos_id, 0, 0, 0, 1
    end
    return 0, 0, 0, 0, 0
end

function ranking_prior.search_logp(lm1, lm2, lm3, lm4, lm_count, prev2, prev1, target)
    local model = ensure_kn()
    if model and model.step then
        return call_model(model, "step", lm1, lm2, lm3, lm4, lm_count, target)
    end
    return logp(prev2, prev1, target), lm1, lm2, lm3, lm4, lm_count
end

local function trailing_selector_span(raw)
    local index = #raw
    while index >= 1 do
        local mark = raw:sub(index, index)
        if mark:match("%d") or mark == ";" or mark == "'" then
            index = index - 1
        else
            break
        end
    end
    return #raw - index
end

local function normalize(raw)
    if not raw then
        return ""
    end
    return raw:lower():gsub("%s+", "")
end

local function has_letter(raw)
    return raw:find("%a") ~= nil
end

local function candidate_chars(candidate)
    if not candidate._chars then
        candidate._chars = utf_chars(candidate.t)
    end
    return candidate._chars
end

local function candidate_char_count(candidate)
    if candidate._char_count == nil then
        candidate._char_count = utf_length(candidate.t)
    end
    return candidate._char_count
end

local function candidate_is_single(candidate)
    if candidate._single == nil then
        candidate._single = candidate_char_count(candidate) == 1
    end
    return candidate._single
end

local function eligible_candidates(candidates, selected_rank, whole_input_edge, allow_duplicate_single, code_length)
    -- 简拼（首字母码，如 nc=内存、yg=一个）只能整段匹配。若允许它出现在长输入
    -- 中间，fancha 会被拆成 fa+nc+ha 组成「发内存哈」、ygpan 组成「一个盘」。
    -- 过滤结果缓存在原候选表上（_no_abbrev），避免每次查询重建。
    if (not whole_input_edge or lexicon_state.strict_abbreviation)
        and not lexicon_state.allow_abbreviation_edges then
        local source = candidates
        if source._no_abbrev then
            candidates = source._no_abbrev
        else
            local kept, found = {}, false
            for index = 1, #source do
                local candidate = source[index]
                if candidate.abbrev then
                    found = true
                else
                    kept[#kept + 1] = candidate
                end
            end
            if found then
                source._no_abbrev = kept
                candidates = kept
            else
                source._no_abbrev = source
            end
        end
        if #candidates == 0 then return candidates end
    end
    allow_duplicate_single = allow_duplicate_single and
        code_length >= lexicon_state.auto_select_min_code_length
    -- Most code lists contain one entry. Reuse that immutable list instead of
    -- storing an identical one-element _duplicate/_rank_N table on every code.
    if #candidates == 1 then
        local candidate = candidates[1]
        if selected_rank > 0 then
            if candidate.r == selected_rank then return candidates end
        elseif whole_input_edge or candidate.r == 1 or
            (allow_duplicate_single and candidate_is_single(candidate)) then
            return candidates
        end
    end
    if selected_rank == 0 then
        if whole_input_edge then
            return candidates
        end
        if allow_duplicate_single then
            -- Rank one plus single-character duplicates; non-first
            -- multi-character words still need an explicit selector.
            local cached = candidates._duplicate
            if cached then
                return cached
            end
            local selected = {}
            for index = 1, #candidates do
                if candidates[index].r == 1 or candidate_is_single(candidates[index]) then
                    selected[#selected + 1] = candidates[index]
                end
            end
            candidates._duplicate = selected
            return selected
        end
    end
    local rank = selected_rank > 0 and selected_rank or 1
    local cache_key = "_rank_" .. tostring(rank)
    local cached = candidates[cache_key]
    if cached then
        return cached
    end
    local selected = {}
    for index = 1, #candidates do
        if candidates[index].r == rank then
            selected[#selected + 1] = candidates[index]
        end
    end
    candidates[cache_key] = selected
    return selected
end

local function has_observed_bigram(previous, target)
    local key = previous .. "\0" .. target
    local cached = observed_cache[key]
    if cached ~= nil then
        return cached
    end
    local model = ensure_kn()
    local value = model and model.has_observed_bigram and
        call_model(model, "has_observed_bigram", previous, target) or false
    local old_key = observed_cache_keys[observed_cache_next]
    if old_key then
        observed_cache[old_key] = nil
    end
    observed_cache[key] = value
    observed_cache_keys[observed_cache_next] = key
    observed_cache_next = observed_cache_next % observed_cache_limit + 1
    return value
end

local function isolation_penalty(text)
    local model = ensure_kn()
    if not model or not model.has_observed_bigram or not text or text == "" or
        not lexicon_state.isolation_enabled then
        return 0
    end
    local cached = isolation_cache[text]
    if cached ~= nil then
        performance.isolation_hits = performance.isolation_hits + 1
        return cached
    end
    performance.isolation_misses = performance.isolation_misses + 1
    local chars = utf_chars(text)
    local penalty = 0
    for index = 1, #chars do
        local rank = (lexicon_state.character_ranks[chars[index]] or
            lexicon_state.unknown_character_rank)
        if rank > isolation_threshold then
            local left_hit = index > 1 and has_observed_bigram(chars[index - 1], chars[index])
            local right_hit = index < #chars and has_observed_bigram(chars[index], chars[index + 1])
            if not left_hit and not right_hit then
                penalty = penalty + isolation_lambda
            end
        end
    end
    local old_key = isolation_cache_keys[isolation_cache_next]
    if old_key then
        -- Evict a batch to keep hash insertion headroom after a rehash.
        for i = 0, math.ceil(ISOLATION_CACHE_ENTRIES / 4) - 1 do
            local slot = (isolation_cache_next + i - 1) % ISOLATION_CACHE_ENTRIES + 1
            local victim = isolation_cache_keys[slot]
            if victim then
                isolation_cache[victim] = nil
                isolation_cache_keys[slot] = nil
            end
        end
    end
    isolation_cache[text] = penalty
    isolation_cache_keys[isolation_cache_next] = text
    isolation_cache_next = isolation_cache_next % ISOLATION_CACHE_ENTRIES + 1
    return penalty
end

-- Evaluate only published/scored paths, never during Beam expansion. Appending
-- an edge can change the old final character's right neighbour, but cannot
-- change any earlier character's isolation status.
local function path_isolation_penalty(item)
    local model = ensure_kn()
    if not item or not model or not model.has_observed_bigram or
        not lexicon_state.isolation_enabled then return 0 end
    if item._isolation_penalty ~= nil then
        performance.isolation_hits = performance.isolation_hits + 1
        return item._isolation_penalty
    end
    performance.isolation_misses = performance.isolation_misses + 1
    local previous = item.previous
    local penalty = path_isolation_penalty(previous)
    local last_char = previous and previous._isolation_last_char
    local last_weight = previous and previous._isolation_last_weight or 0.0
    local chars = item.edge_chars or {}
    local edge_factor = item.edge_primary_single and
        (item.edge_code_length or 0) >= ranking_prior.canonical_isolation_min_code_length and
        ranking_prior.canonical_isolation_factor or 1.0
    for i = 1, #chars do
        local ch = chars[i]
        local rank = lexicon_state.character_ranks[ch] or lexicon_state.unknown_character_rank
        local rare = rank > isolation_threshold
        local rare_weight = rare and edge_factor or 0.0
        local linked = last_char and (last_weight > 0.0 or rare_weight > 0.0) and
            has_observed_bigram(last_char, ch)
        if last_weight > 0.0 and linked then
            penalty = penalty - isolation_lambda * last_weight
        end
        last_weight = rare and not linked and rare_weight or 0.0
        if last_weight > 0.0 then
            penalty = penalty + isolation_lambda * last_weight
        end
        last_char = ch
    end
    item._isolation_penalty = penalty
    item._isolation_last_char = last_char
    item._isolation_last_weight = last_weight
    item._isolation_last_isolated = last_weight > 0.0
    return penalty
end

-- Independent full-path oracle used by regressions.  This deliberately does
-- not read or populate the lazy per-node isolation cache above.
ranking_prior.reference_path_isolation_penalty = function(item)
    local model = ensure_kn()
    if not item or not model or not model.has_observed_bigram or
        not lexicon_state.isolation_enabled then return 0 end
    local edges = {}
    while item and item.previous do
        table.insert(edges, 1, item)
        item = item.previous
    end
    local penalty, last_char, last_weight = 0.0, nil, 0.0
    for _, edge in ipairs(edges) do
        local edge_factor = edge.edge_primary_single and
            (edge.edge_code_length or 0) >=
                ranking_prior.canonical_isolation_min_code_length and
            ranking_prior.canonical_isolation_factor or 1.0
        for _, ch in ipairs(edge.edge_chars or {}) do
            local rank = lexicon_state.character_ranks[ch] or
                lexicon_state.unknown_character_rank
            local rare_weight = rank > isolation_threshold and edge_factor or 0.0
            local linked = last_char and (last_weight > 0.0 or rare_weight > 0.0) and
                has_observed_bigram(last_char, ch)
            if last_weight > 0.0 and linked then
                penalty = penalty - isolation_lambda * last_weight
            end
            last_weight = rare_weight > 0.0 and not linked and rare_weight or 0.0
            if last_weight > 0.0 then
                penalty = penalty + isolation_lambda * last_weight
            end
            last_char = ch
        end
    end
    return penalty
end

local function parse_selector(raw, code_end)
    local next_index = code_end + 1
    if next_index > #raw then
        return 0, code_end
    end
    local mark = raw:sub(next_index, next_index)
    if mark == ";" then
        return 2, next_index
    end
    if mark == "'" then
        return 3, next_index
    end
    if mark:match("%d") then
        local digit_end = next_index
        while digit_end < #raw and raw:sub(digit_end + 1, digit_end + 1):match("%d") do
            digit_end = digit_end + 1
        end
        local token = raw:sub(next_index, digit_end)
        if token == "0" then
            return 10, digit_end
        end
        return tonumber(token) or 0, digit_end
    end
    return 0, code_end
end

local function advance_required_prefix(required, matched_length, candidate_text)
    if matched_length >= #required then
        return matched_length
    end
    candidate_text = candidate_text or ""
    local compare_length = math.min(#candidate_text, #required - matched_length)
    if compare_length == 0 or
        required:sub(matched_length + 1, matched_length + compare_length) ~=
        candidate_text:sub(1, compare_length) then
        return nil
    end
    return math.min(#required, matched_length + #candidate_text)
end

local function has_complete_candidate(raw_code, required_text_prefix, excluded_text, group_eligible_only, locked)
    local raw = normalize(raw_code)
    if raw == "" or not has_letter(raw) then
        return false
    end

    local required = required_text_prefix or ""
    if required == "" and not excluded_text and not group_eligible_only and not locked then
        local reachable = { [0] = true }
        for position = 0, #raw - 1 do
            if reachable[position] then
                for i = 1, #lexicon_state.lengths do
                    local code_end = position + lexicon_state.lengths[i]
                    if code_end <= #raw then
                        local candidates = lexicon_state.codes[raw:sub(position + 1, code_end)]
                        if candidates then
                            local selected_rank, consumed_end = parse_selector(raw, code_end)
                            local whole_input_edge = position == 0 and consumed_end == #raw
                            if not (#raw > 1 and consumed_end - position < 2) and
                                #eligible_candidates(candidates, selected_rank,
                                    whole_input_edge, active_allow_duplicate_single,
                                    code_end - position) > 0 then
                                reachable[consumed_end] = true
                            end
                        end
                    end
                end
            end
        end
        return reachable[#raw] or false
    end

    local first_ranks_only = group_eligible_only and not raw:find("[;'0-9]")
    local stride = excluded_text and (#excluded_text + 2) or 1
    local states = {}
    for index = 0, #raw do states[index] = {} end
    local start, matched, excluded = 0, 0, 0
    if locked then
        local prefix = normalize(locked.raw)
        matched = math.min(#required, #locked.text)
        if raw:sub(1, #prefix) ~= prefix or required:sub(1, matched) ~= locked.text:sub(1, matched) then return false end
        start = #prefix
        if excluded_text then excluded = excluded_text:sub(1, #locked.text) == locked.text and #locked.text or #excluded_text + 1 end
        if start == #raw then return matched == #required and (not excluded_text or excluded ~= #excluded_text) end
    end
    states[start][matched * stride + excluded] = true
    for position = start, #raw - 1 do
        if next(states[position]) then
            for i = 1, #lexicon_state.lengths do
                local code_length = lexicon_state.lengths[i]
                local code_end = position + code_length
                if code_end <= #raw then
                    local candidates = lexicon_state.codes[raw:sub(position + 1, code_end)]
                    if candidates then
                        local selected_rank, consumed_end = parse_selector(raw, code_end)
                        local whole_input_edge = position == 0 and consumed_end == #raw
                        if not (#raw > 1 and consumed_end - position < 2) then
                            local selected = eligible_candidates(
                                candidates, selected_rank, whole_input_edge,
                                active_allow_duplicate_single, code_length)
                            for packed in pairs(states[position]) do
                                local matched_length = math.floor(packed / stride)
                                for candidate_index = 1, #selected do
                                    local candidate = selected[candidate_index]
                                    local next_matched = advance_required_prefix(
                                        required,
                                        matched_length,
                                        candidate.t)
                                    if next_matched and (not first_ranks_only or candidate.r == 1 or
                                        (active_allow_duplicate_single and
                                         code_length >= lexicon_state.auto_select_min_code_length and
                                         candidate_is_single(candidate))) then
                                        local next_excluded = packed % stride
                                        if excluded_text and next_excluded <= #excluded_text then
                                            if excluded_text:sub(next_excluded + 1,
                                                next_excluded + #candidate.t) == candidate.t then
                                                next_excluded = next_excluded + #candidate.t
                                            else
                                                next_excluded = #excluded_text + 1
                                            end
                                        end
                                        if consumed_end == #raw and next_matched == #required and
                                            (not excluded_text or next_excluded ~= #excluded_text) then
                                            return true
                                        end
                                        states[consumed_end][next_matched * stride + next_excluded] = true
                                    end
                                end
                            end
                        end
                    end
                end
            end
        end
    end
    return false
end

local function state_better_rank_first(left, right)
    local left_rank = left.max_rank or 1
    local right_rank = right.max_rank or 1
    if left_rank ~= right_rank then
        return left_rank < right_rank
    end
    if left.score == right.score then
        return left.text < right.text
    end
    return left.score > right.score
end

local function state_better_score_first(left, right)
    if left.score == right.score then
        local left_rank = left.max_rank or 1
        local right_rank = right.max_rank or 1
        if left_rank ~= right_rank then
            return left_rank < right_rank
        end
        return left.text < right.text
    end
    return left.score > right.score
end

-- Without an n-gram model the per-character reward dominates the score and
-- multi-segment concatenations would outrank direct code entries. Fall back
-- to lexicon rank first, then fewer lexicon edges, then score.
local function state_better_no_model(left, right)
    local left_rank = left.max_rank or 1
    local right_rank = right.max_rank or 1
    if left_rank ~= right_rank then
        return left_rank < right_rank
    end
    local left_edges = left.edge_count or 0
    local right_edges = right.edge_count or 0
    if left_edges ~= right_edges then
        return left_edges < right_edges
    end
    if left.score == right.score then
        return left.text < right.text
    end
    return left.score > right.score
end

-- Mirrors SentenceInputDecoder.GetBeamStateComparison. Resolve this once per
-- bucket instead of probing model availability for every heap comparison.
local function current_state_comparator()
    if not ensure_kn() then
        return state_better_no_model
    end
    if active_allow_duplicate_single then
        return state_better_score_first
    end
    return state_better_rank_first
end

learning.source_direct, learning.source_composed = 1, 2
function learning.source_union(a, b)
    a, b = a or 0, b or 0
    if a == 0 then return b end
    if b == 0 or a == b then return a end
    return 3
end
function learning.candidate_is_direct(item)
    local source = item and item.source_mask or 0
    return source == learning.source_direct or source == 3
end
function learning.candidate_is_composed_only(item)
    return item and item.source_mask == learning.source_composed
end

local function duplicate_better(item, previous)
    if (item.learning_score or 0) > 0 or (previous.learning_score or 0) > 0 or
        (item.learning_potential or 0) > 0 or (previous.learning_potential or 0) > 0 then
        return item.score + (item.learning_potential or 0) > previous.score + (previous.learning_potential or 0)
    end
    local item_rank = item.max_rank or 1
    local previous_rank = previous.max_rank or 1
    if item_rank ~= previous_rank then
        return item_rank < previous_rank
    end
    if item.score ~= previous.score then
        return item.score > previous.score
    end
    return (item.edge_count or 0) < (previous.edge_count or 0)
end

local function logsumexp(left, right)
    local maximum = math.max(left, right)
    return maximum + math.log(math.exp(left - maximum) + math.exp(right - maximum))
end

local function new_bucket()
    return {}
end

local function add_aggregated(bucket, item)
    local best = bucket._best
    local mass = bucket._mass
    local previous = best[item.text]
    local item_mass = item.mass_score or item.score
    if not previous then
        best[item.text] = item
        mass[item.text] = item_mass
        bucket._order[#bucket._order + 1] = item.text
    else
        mass[item.text] = logsumexp(mass[item.text], item_mass)
        local source = learning.source_union(previous.source_mask, item.source_mask)
        local direct_rank = math.min(previous.direct_rank or math.huge, item.direct_rank or math.huge)
        if duplicate_better(item, previous) then
            best[item.text] = item
        end
        best[item.text].source_mask = source
        best[item.text].direct_rank = direct_rank
    end
    best[item.text].mass_score = mass[item.text]
end

local function ensure_aggregated(bucket)
    if bucket._best then
        return
    end
    local best = {}
    local mass = {}
    local order = {}
    for i = 1, #bucket do
        local item = bucket[i]
        local previous = best[item.text]
        local item_mass = item.mass_score or item.score
        if mass[item.text] == nil then
            mass[item.text] = item_mass
        else
            mass[item.text] = logsumexp(mass[item.text], item_mass)
        end
        if not previous then
            order[#order + 1] = item.text
            best[item.text] = item
        else
            local source = learning.source_union(previous.source_mask, item.source_mask)
            local direct_rank = math.min(previous.direct_rank or math.huge, item.direct_rank or math.huge)
            if duplicate_better(item, previous) then
                best[item.text] = item
            end
            best[item.text].source_mask = source
            best[item.text].direct_rank = direct_rank
        end
    end
    for i = #bucket, 1, -1 do
        bucket[i] = nil
    end
    for i = 1, #order do
        best[order[i]].mass_score = mass[order[i]]
    end
    bucket._best = best
    bucket._mass = mass
    bucket._order = order
end

local function add_state(bucket, item)
    if correction.searching then return correction.add(bucket, item) end
    if bucket._frozen then
        bucket._frozen = nil
        ensure_aggregated(bucket)
    end
    if bucket._best then
        add_aggregated(bucket, item)
        return
    end
    bucket[#bucket + 1] = item
    if #bucket >= aggregate_during_expansion_threshold then
        ensure_aggregated(bucket)
    end
end

local function sift_worst_up(heap, index, better)
    while index > 1 do
        local parent = math.floor(index / 2)
        if not better(heap[parent], heap[index]) then
            return
        end
        heap[parent], heap[index] = heap[index], heap[parent]
        index = parent
    end
end

local function sift_worst_down(heap, index, better)
    while true do
        local left = index * 2
        if left > #heap then
            return
        end
        local right = left + 1
        local worse = left
        if right <= #heap and better(heap[left], heap[right]) then
            worse = right
        end
        if not better(heap[index], heap[worse]) then
            return
        end
        heap[index], heap[worse] = heap[worse], heap[index]
        index = worse
    end
end

local function select_exact_top(values, limit, better)
    better = better or state_better_rank_first
    local heap = {}
    for i = 1, #values do
        local item = values[i]
        if #heap < limit then
            heap[#heap + 1] = item
            sift_worst_up(heap, #heap, better)
        elseif better(item, heap[1]) then
            heap[1] = item
            sift_worst_down(heap, 1, better)
        end
    end
    table.sort(heap, better)
    return heap
end

local function dedup_limit(bucket, limit)
    if not bucket then
        return new_bucket()
    end
    if bucket._frozen then
        return bucket
    end
    ensure_aggregated(bucket)
    local result = {}
    for i = 1, #bucket._order do
        local selected = bucket._best[bucket._order[i]]
        if selected then
            result[#result + 1] = selected
        end
    end
    local truncated_now = #result > limit
    local truncated = (bucket._truncated or false) or truncated_now
    local better = current_state_comparator()
    local learned, has_direct = false, false
    for _, item in ipairs(result) do
        learned = learned or (item.learning_score or 0) > 0
        has_direct = has_direct or learning.candidate_is_direct(item)
    end
    if learned then better = state_better_score_first end
    local preserve_direct = learned and has_direct
    if preserve_direct then
        table.sort(result, better)
        learning.apply_source_ordering("", result)
    end
    if truncated_now then
        local reserved
        for _, item in ipairs(result) do
            if (item.learning_potential or 0) > 0 then
                reserved = reserved or {}; reserved[#reserved + 1] = item
            end
        end
        if reserved then
            table.sort(reserved, function(a, b) return a.score + a.learning_potential > b.score + b.learning_potential end)
        end
        if preserve_direct then
            for i = #result, limit + 1, -1 do result[i] = nil end
        else
            result = select_exact_top(result, limit, better)
        end
        if reserved then
            local kept, added = {}, 0
            for _, item in ipairs(result) do kept[item] = true end
            for _, item in ipairs(reserved) do
                if added == 4 then break end
                if not kept[item] then result[#result + 1] = item; added = added + 1 end
            end
        end
    elseif not preserve_direct then
        table.sort(result, better)
    end
    -- result is private to this invocation; publishing it directly avoids
    -- allocating/copying a second array without touching an older snapshot.
    result._truncated = truncated
    result._frozen = true
    return result
end

local function new_states(length)
    local states = {}
    for index = 0, length do
        states[index] = new_bucket()
    end
    local lm1, lm2, lm3, lm4, lm_count = ranking_prior.begin_search_history()
    add_state(states[0], {
        score = 0,
        mass_score = 0,
        text = "",
        lm1 = lm1,
        lm2 = lm2,
        lm3 = lm3,
        lm4 = lm4,
        lm_count = lm_count,
        prev2 = BOS,
        prev1 = BOS,
        max_rank = 1,
        supplement_state = 1,
        supplement_score = 0.0,
        code_score = 0.0,
        previous = nil,
        text_length = 0,
        text_char_count = 0,
        raw_length = 0,
        edge_count = 0
    })
    return states
end

local function expand_range(raw, states, from_pos, length, minimum_consumed_end)
    minimum_consumed_end = minimum_consumed_end or -1
    -- Collect shape evidence on paths but do not put it into Beam scores.
    -- The existing LM keeps complete control of candidate generation and the
    -- prior is applied only after a path reaches the final boundary.
    local code_reward_per_key = ensure_kn() and ranking_prior.canonical_code_reward or 0.0
    local protect_primary_rare = ranking_prior.canonical_isolation_factor < 1.0
    for position = from_pos, length - 1 do
        if correction.searching then correction.searching.position = position end
        local current = correction.searching and
            correction.current(states[position], correction.searching.exact[position], position) or
            dedup_limit(states[position], beam_limit_at(position))
        states[position] = current
        if #current > 0 then
            for i = 1, #lexicon_state.lengths do
                local code_length = lexicon_state.lengths[i]
                if position + code_length <= length then
                    local original_code = raw:sub(position + 1, position + code_length)
                    local variants = correction.searching and correction.variants(original_code, lexicon_state)
                    for vi = 0, variants and #variants or 0 do
                        local variant = vi > 0 and variants[vi] or nil
                        local code = variant and variant.code or original_code
                        local candidates = lexicon_state.codes[code]
                        if candidates then
                            local selected_rank, consumed_end = parse_selector(raw, position + code_length)
                            local whole_input_edge = position == 0 and consumed_end == length
                            if consumed_end > minimum_consumed_end and
                                not (variant and selected_rank > 0) and
                                not (length > 1 and consumed_end - position < 2 and
                                    not (lexicon_state.allow_short_positions and
                                        lexicon_state.allow_short_positions[position])) then
                                local selected_candidates = eligible_candidates(
                                    candidates, selected_rank, whole_input_edge,
                                    active_allow_duplicate_single, code_length)
                                -- A descendant cannot recover probability mass
                                -- already discarded at an earlier lattice boundary.
                                if #selected_candidates > 0 and current._truncated then
                                    states[consumed_end]._truncated = true
                                end
                                for c = 1, #current do
                                    local item = current[c]
                                    local edits = (item.correction_count or 0) + (variant and variant.count or 0)
                                    if not correction.searching or (edits > 0 and edits <= 2) then
                                        for k = 1, #selected_candidates do
                                            local candidate = selected_candidates[k]
                                            local score = item.score
                                            local prev2, prev1 = item.prev2, item.prev1
                                            local lm1, lm2, lm3, lm4, lm_count =
                                                item.lm1, item.lm2, item.lm3, item.lm4, item.lm_count
                                            local supplement_state = item.supplement_state or 1
                                            local supplement_added = 0.0
                                            local chars = candidate_chars(candidate)
                                            if not correction.searching or correction.reserve(edits,#chars) then
                                            for ci = 1, #chars do
                                                local probability
                                                probability, lm1, lm2, lm3, lm4, lm_count = ranking_prior.search_logp(
                                                    lm1, lm2, lm3, lm4, lm_count,
                                                    prev2, prev1, chars[ci])
                                                score = score + probability
                                                score = score + emitted_character_reward
                                                if has_supplements then
                                                    local supplement_reward
                                                    supplement_state, supplement_reward = supplement.advance(
                                                        supplement_matcher, supplement_state, chars[ci])
                                                    score = score + supplement_reward
                                                    supplement_added = supplement_added + supplement_reward
                                                end
                                                prev2 = prev1
                                                prev1 = chars[ci]
                                            end
                                            if selected_rank == 0 then
                                                if candidate._log_rank == nil then
                                                    candidate._log_rank = math.log(candidate.r)
                                                end
                                                score = score - rank_penalty * candidate._log_rank
                                            end
                                            -- 自造词：只在「输入正好是造词时用的那条编码」的边上加权；
                                            -- 该编码被 Tab 纠错学成别的词后就不再加（见 supplement.refresh）。
                                            -- 加权记进 supplement_added，所以和补全表一样不进 mass_score，
                                            -- 也不改变提前上屏以外的其它启发式。
                                            if candidate.user and selected_rank == 0 then
                                                local user_demoted = lexicon_state.user_demoted
                                                if not (user_demoted and user_demoted[code] and
                                                    user_demoted[code][candidate.t]) then
                                                    score = score + supplement.user_word_reward
                                                    supplement_added = supplement_added +
                                                        supplement.user_word_reward
                                                end
                                            end
                                            local code_reward_added = 0.0
                                            if code_reward_per_key > 0.0 and selected_rank == 0 and
                                                candidate.primary_single and #chars == 1 then
                                                -- Longer primary spellings carry more
                                                -- shape evidence than two-key ones.
                                                -- Summing covered raw keys also makes
                                                -- the feature neutral when two paths
                                                -- both explain every key canonically.
                                                code_reward_added = code_reward_per_key * code_length
                                            end
                                            local whole_input_single_character_reward_added = 0.0
                                            if whole_input_edge and selected_rank == 0 and
                                                candidate.whole_single_reward_eligible and
                                                candidate_is_single(candidate) then
                                                whole_input_single_character_reward_added =
                                                    whole_input_single_character_reward
                                                score = score + whole_input_single_character_reward_added
                                            end
                                            local text = item.text .. candidate.t
                                            -- 自造词不按「整段直配边」处理：它和普通组句边一样参与
                                            -- 学习/调频，否则永远钉在首位、Tab 选重也调不动。
                                            local direct_edge = item.previous == nil and position == 0 and
                                                whole_input_edge and not candidate.user
                                            local learned = item.learning_score or 0
                                            local potential = 0
                                            local learning_early_bonus = item.learning_early_commit_bonus or 0
                                            if not correction.searching and not item.correction_history then
                                                learned, potential, learning_early_bonus = learning.reward(
                                                    learning_index, learning_mode, raw, text, consumed_end, item)
                                                if learned > 0 or potential > 0 then learning_affected = true end
                                            end
                                            if direct_edge then learning_early_bonus = 0 end
                                            if correction.searching then learned, potential, learning_early_bonus = 0, 0, 0 end
                                            add_state(states[consumed_end], {
                                                score = score + learned - (item.learning_score or 0) -
                                                    (variant and variant.count * correction.search_penalty or 0),
                                                correction_count = correction.searching and edits or nil,
                                                corrected_code = variant and code or nil,
                                                correction_history = item.correction_history,
                                                learning_score = learned,
                                                learning_potential = potential,
                                                learning_early_commit_bonus = learning_early_bonus,
                                                mass_score = (item.mass_score or item.score) +
                                                    score - item.score - supplement_added -
                                                    whole_input_single_character_reward_added,
                                                text = text,
                                                lm1 = lm1,
                                                lm2 = lm2,
                                                lm3 = lm3,
                                                lm4 = lm4,
                                                lm_count = lm_count,
                                                prev2 = prev2,
                                                prev1 = prev1,
                                                max_rank = math.max(item.max_rank or 1, candidate.r),
                                                source_mask = direct_edge and learning.source_direct or learning.source_composed,
                                                direct_rank = direct_edge and candidate.r or math.huge,
                                                supplement_state = supplement_state,
                                                supplement_score = (item.supplement_score or 0.0) +
                                                    supplement_added,
                                                code_score = (item.code_score or 0.0) +
                                                    code_reward_added,
                                                previous = item,
                                                edge_chars = chars,
                                                edge_primary_single =
                                                    protect_primary_rare and #chars == 1 and
                                                    (candidate.primary_single or selected_rank > 0),
                                                edge_code_length = protect_primary_rare and code_length or nil,
                                                text_length = #text,
                                                text_char_count = (utf8 and utf8.len and item.text_char_count) and
                                                    item.text_char_count + #chars or nil,
                                                raw_length = consumed_end,
                                                edge_count = (item.edge_count or 0) + 1
                                            })
                                            end -- whole-edge budget reservation
                                        end
                                    end
                                end
                            end
                        end
                    end
                end
            end
        end
    end
end

local function segmented_from_path(raw, path)
    if not raw or raw == "" or not path then
        return ""
    end
    local ends = {}
    while path and (path.raw_length or 0) > 0 do
        ends[#ends + 1] = path.raw_length
        path = path.previous
    end
    local pieces = {}
    local start = 1
    for index = #ends, 1, -1 do
        local finish = ends[index]
        pieces[#pieces + 1] = raw:sub(start, finish)
        start = finish + 1
    end
    return table.concat(pieces, " ")
end

local candidate_display_meta = {
    __index = function(item, key)
        if key == "segmented" then
            local value = segmented_from_path(item._raw, item.path)
            rawset(item, key, value)
            return value
        end
    end
}

local function evaluate_state(item)
    local eos_score = ranking_prior.search_logp(
        item.lm1, item.lm2, item.lm3, item.lm4, item.lm_count,
        item.prev2, item.prev1, EOS)
    local ending_adjustment = eos_score - path_isolation_penalty(item) +
        (item.code_score or 0.0)
    -- Code-conditioned rare-character relief is a ranking heuristic, just
    -- like the canonical-code and supplement priors.  Confidence keeps the
    -- legacy text-only isolation term so the heuristic cannot manufacture a
    -- high-share early commit.
    local confidence_ending_adjustment = eos_score - isolation_penalty(item.text)
    local confidence_score = (item.mass_score or item.score) + confidence_ending_adjustment
    local direct = learning.candidate_is_direct(item)
    local personalization = math.min(ranking_prior.personalized_early_commit_cap,
        ranking_prior.supplement_early_commit_contribution(item.supplement_score or 0) +
        (direct and 0 or (item.learning_early_commit_bonus or 0)))
    return {
        score = item.score + ending_adjustment,
        confidence_score = confidence_score,
        early_commit_confidence_score = confidence_score + personalization,
        text = item.text,
        prev2 = item.prev2,
        prev1 = item.prev1,
        max_rank = math.max(1, item.max_rank or 1),
        supplement_score = item.supplement_score or 0.0,
        code_score = item.code_score or 0.0,
        learning_score = item.learning_score or 0,
        source_mask = item.source_mask or 0,
        direct_rank = item.direct_rank or math.huge,
        edge_count = item.edge_count or 0,
        path = item
    }
end

-- Partial tails are probability evidence, not menu candidates. Preserve the
-- exact confidence operation order, but do not compute unused ranking priors.
local function evaluate_evidence_state(item)
    local confidence_ending_adjustment = ranking_prior.search_logp(
        item.lm1, item.lm2, item.lm3, item.lm4, item.lm_count,
        item.prev2, item.prev1, EOS) - isolation_penalty(item.text)
    local base_confidence = (item.mass_score or item.score) + confidence_ending_adjustment
    local personalization = math.min(ranking_prior.personalized_early_commit_cap,
        ranking_prior.supplement_early_commit_contribution(item.supplement_score or 0) +
        (learning.candidate_is_direct(item) and 0 or (item.learning_early_commit_bonus or 0)))
    return {text=item.text, path=item, confidence_score=base_confidence,
        early_commit_confidence_score=base_confidence + personalization}
end

local function add_early_commit_pool_candidate(pool, pool_index, candidate)
    if not candidate.text or candidate.text == "" then
        return
    end
    local raw_length = candidate.path and candidate.path.raw_length or 0
    local boundary = pool_index[raw_length]
    if not boundary then
        boundary = {}
        pool_index[raw_length] = boundary
    end
    local position = boundary[candidate.text]
    if not position then
        pool[#pool + 1] = candidate
        boundary[candidate.text] = #pool
        return
    end
    local previous = pool[position]
    local combined = logsumexp(previous.confidence_score, candidate.confidence_score)
    local combined_early = logsumexp(ranking_prior.early_confidence(previous), ranking_prior.early_confidence(candidate))
    -- Copy only on a collision: completed candidates also belong to the menu
    -- and must not have their probability mass changed by dropped-tail merges.
    local best = ranking_prior.early_confidence(candidate) > ranking_prior.early_confidence(previous) and candidate or previous
    pool[position] = {text=best.text, confidence_score=combined,
        early_commit_confidence_score=combined_early, path=best.path}
end

-- Per-(text prefix, raw boundary) evidence, mirroring
-- SentenceInputDecoder.BuildPrefixEvidence. Boundary mass is counted once per
-- candidate and raw boundary so negligible crossing paths cannot veto an
-- otherwise closed boundary.
local function build_prefix_evidence(pool)
    if #pool == 0 then return {} end
    local base_max, early_max = pool[1].confidence_score or pool[1].score, ranking_prior.early_confidence(pool[1])
    for i = 2, #pool do
        base_max = math.max(base_max, pool[i].confidence_score or pool[i].score)
        early_max = math.max(early_max, ranking_prior.early_confidence(pool[i]))
    end
    local base_total, early_total = 0, 0
    local mass_by_boundary, order, base_boundary_mass = {}, {}, {}
    for i = 1, #pool do
        local item = pool[i]
        local base_weight = math.exp((item.confidence_score or item.score) - base_max)
        local early_weight = math.exp(ranking_prior.early_confidence(item) - early_max)
        base_total = base_total + base_weight
        early_total = early_total + early_weight
        local state = item.path
        while state do
            local prefix_text = state.text
            if prefix_text == nil then
                local text_length = state.text_length or 0
                prefix_text = text_length > 0 and item.text:sub(1, text_length) or ""
            end
            if prefix_text ~= "" and #prefix_text <= #item.text then
                local boundary = mass_by_boundary[state.raw_length]
                if not boundary then boundary = {}; mass_by_boundary[state.raw_length] = boundary end
                local entry = boundary[prefix_text]
                if not entry then
                    entry = {text=prefix_text,raw_length=state.raw_length,base_weight=0.0,early_weight=0.0,
                        text_char_count=state.text_char_count or utf_length(prefix_text)}
                    boundary[prefix_text] = entry; order[#order + 1] = entry
                end
                entry.base_weight = entry.base_weight + base_weight
                entry.early_weight = entry.early_weight + early_weight
                base_boundary_mass[state.raw_length] = (base_boundary_mass[state.raw_length] or 0) + base_weight
            end
            state = state.previous
        end
    end
    if base_total <= 0 or early_total <= 0 then return {} end
    for i = 1, #order do
        local entry = order[i]
        local boundary_share = (base_boundary_mass[entry.raw_length] or 0) / base_total
        entry.share = entry.early_weight / early_total
        entry.base_share = entry.base_weight / base_total
        entry.boundary_share = boundary_share
        entry.boundary_closed = boundary_share >= early_commit_closed_boundary_share
        entry.base_weight, entry.early_weight = nil, nil
    end
    order._by_boundary = mass_by_boundary
    return order
end

local function has_low_confidence_completed_generation(candidates)
    if #candidates == 0 then
        return false
    end
    local max_score = candidates[1].confidence_score or candidates[1].score
    for i = 2, #candidates do
        local score = candidates[i].confidence_score or candidates[i].score
        if score > max_score then
            max_score = score
        end
    end
    local total = 0
    for i = 1, #candidates do
        total = total + math.exp((candidates[i].confidence_score or candidates[i].score) - max_score)
    end
    return total > 0 and 1.0 / total < early_commit_minimum_share
end

local function incomplete_code_tail(tail)
    if tail == "" or not tail:match("^[A-Za-z]+$") or
        not lexicon_state.proper_code_prefixes[tail] then
        return false
    end
    return #tail < 2 or lexicon_state.codes[tail] == nil
end

local function truncated_early_commit_evidence()
    return {
        prefixes = {},
        proposal = "",
        proposal_share = 0.0,
        raw_lengths = {},
        neutral_incomplete_tail = false,
        merged_incomplete_tail = false,
        neutral_low_confidence = false,
        confidence_truncated = true
    }
end

local function build_early_commit_evidence(
    raw, states, completed, completed_truncated, required_text_prefix)
    performance.early_evidence_builds = performance.early_evidence_builds + 1
    -- Preserve retained mass for the strong-truncated policy. The commit layer
    -- still requires model-only strong evidence and never lets personalization
    -- turn truncated evidence into strong evidence.
    local pool = {}
    local pool_index = {}
    local visible = {}
    for i = 1, #completed do
        local candidate = completed[i]
        if candidate.text and candidate.text ~= "" and
            (required_text_prefix == "" or
             candidate.text:sub(1, #required_text_prefix) == required_text_prefix) then
            visible[#visible + 1] = candidate
            add_early_commit_pool_candidate(pool, pool_index, candidate)
        end
    end

    local truncated = completed_truncated or false
    local merged_incomplete_tail = false
    local maximum_tail_length = math.min(lexicon_state.max_code_len - 1, #raw - 1)
    for tail_length = 1, maximum_tail_length do
        local consumed_length = #raw - tail_length
        local tail = raw:sub(consumed_length + 1)
        if incomplete_code_tail(tail) and states[consumed_length] then
            local partial = dedup_limit(
                states[consumed_length], beam_limit_at(consumed_length))
            states[consumed_length] = partial
            local added = false
            for i = 1, #partial do
                local candidate = evaluate_evidence_state(partial[i])
                if candidate.text and candidate.text ~= "" and
                    (required_text_prefix == "" or
                     candidate.text:sub(1, #required_text_prefix) == required_text_prefix) then
                    add_early_commit_pool_candidate(pool, pool_index, candidate)
                    added = true
                end
            end
            if added then
                merged_incomplete_tail = true
                truncated = truncated or (partial._truncated or false)
            end
        end
    end

    local prefixes = build_prefix_evidence(pool)

    local proposal = ""
    local proposal_share = 0.0
    local proposal_raw_length = 0
    local proposal_chars = 0
    local raw_lengths = {}
    for i = 1, #prefixes do
        local prefix = prefixes[i]
        if prefix.boundary_closed then
            local current = raw_lengths[prefix.text]
            if not current or prefix.share > current.share or
                (prefix.share == current.share and
                 prefix.raw_length < current.raw_length) then
                raw_lengths[prefix.text] = prefix
            end
            if prefix.share >= early_commit_minimum_share then
                local replace = proposal == ""
                if not replace then
                    local prefix_chars = prefix.text_char_count or utf_length(prefix.text)
                    if prefix_chars ~= proposal_chars then
                        replace = prefix_chars > proposal_chars
                    elseif prefix.share ~= proposal_share then
                        replace = prefix.share > proposal_share
                    else
                        replace = prefix.raw_length < proposal_raw_length
                    end
                end
                if replace then
                    proposal = prefix.text
                    proposal_share = prefix.share
                    proposal_raw_length = prefix.raw_length
                    proposal_chars = prefix.text_char_count or utf_length(prefix.text)
                end
            end
        end
    end
    local raw_length_values = {}
    for text, prefix in pairs(raw_lengths) do
        raw_length_values[text] = prefix.raw_length
    end

    return {
        prefixes = prefixes,
        proposal = proposal,
        proposal_share = proposal_share,
        raw_lengths = raw_length_values,
        neutral_incomplete_tail = #visible == 0 and merged_incomplete_tail,
        merged_incomplete_tail = merged_incomplete_tail,
        neutral_low_confidence = has_low_confidence_completed_generation(visible),
        confidence_truncated = truncated
    }
end

-- With the duplicate single-character option enabled, segmented candidate
-- lists compete by score; whole-input single edges keep lexicon-rank order.
local function prefer_score_over_lexicon_rank(values)
    if not active_allow_duplicate_single then
        return false
    end
    for i = 1, #values do
        local path = values[i].path
        if path and path.previous and (path.previous.raw_length or 0) > 0 then
            return true
        end
    end
    return false
end

function learning.apply_source_ordering(raw, candidates)
    if #candidates < 2 then return candidates end
    local has_direct = false
    for i = 1, #candidates do
        if learning.candidate_is_direct(candidates[i]) then has_direct = true; break end
    end
    if not has_direct then return candidates end
    local base, direct, composed = {}, {}, {}
    for i = 1, #candidates do
        local item = candidates[i]
        if base[item.text] == nil then base[item.text] = i end
        if learning.candidate_is_direct(item) then direct[#direct + 1] = item
        else composed[#composed + 1] = item end
    end
    table.sort(direct, function(a, b)
        local ar, br = a.direct_rank or math.huge, b.direct_rank or math.huge
        if ar ~= br then return ar < br end
        return (base[a.text] or math.huge) < (base[b.text] or math.huge)
    end)
    if #direct == 0 or #composed == 0 then
        if #composed == 0 then
            for i = 1, #direct do candidates[i] = direct[i] end
        end
        return candidates
    end
    -- Ordinary learning changes final scores. Preserve the Direct rank chain:
    -- the strongest remaining Direct score carries only its necessary prefix.
    -- Empty/unrelated history retains the previous source-stable baseline.
    local learned, suffix_max = false, {}
    for _, item in ipairs(candidates) do
        if (item.learning_score or 0) > 0 then learned = true; break end
    end
    if learned then
        for i = #direct, 1, -1 do
            suffix_max[i] = math.max(direct[i].score or -math.huge, suffix_max[i + 1] or -math.huge)
        end
    end
    local merged, di, ci = {}, 1, 1
    while di <= #direct and ci <= #composed do
        local d, c = direct[di], composed[ci]
        local take_direct
        if learned and math.abs(suffix_max[di] - (c.score or -math.huge)) > 1e-12 then
            take_direct = suffix_max[di] > (c.score or -math.huge)
        else
            take_direct = (base[d.text] or math.huge) < (base[c.text] or math.huge)
        end
        if take_direct then merged[#merged + 1] = direct[di]; di = di + 1
        else merged[#merged + 1] = composed[ci]; ci = ci + 1 end
    end
    while di <= #direct do merged[#merged + 1] = direct[di]; di = di + 1 end
    while ci <= #composed do merged[#merged + 1] = composed[ci]; ci = ci + 1 end
    for i = 1, #merged do candidates[i] = merged[i] end
    return candidates
end

local function emit(raw, states, length, include_early_commit, required_text_prefix)
    local completed = dedup_limit(states[length], beam_limit_at(length))
    states[length] = completed
    local all_candidates = {}
    for i = 1, #completed do
        all_candidates[i] = evaluate_state(completed[i])
    end
    local better
    if not ensure_kn() then
        better = state_better_no_model
    else
        better = prefer_score_over_lexicon_rank(all_candidates)
            and state_better_score_first
            or state_better_rank_first
    end
    local learned, has_direct = false, false
    for _, item in ipairs(all_candidates) do
        learned = learned or (item.learning_score or 0) > 0
        has_direct = has_direct or learning.candidate_is_direct(item)
    end
    if learned then better = state_better_score_first end
    local result
    if learned and has_direct then
        table.sort(all_candidates, better)
        learning.apply_source_ordering(raw, all_candidates)
        result = {}
        for i = 1, math.min(#all_candidates, candidate_limit) do result[i] = all_candidates[i] end
    else
        result = select_exact_top(all_candidates, candidate_limit, better)
    end
    if #result > 1 and ranking_prior.lexical_model and
        ranking_prior.lexical_prior_weight > 0.0 and ensure_kn() then
        -- Rerank only the first five displayed candidates. Character LM
        -- remains responsible for candidate generation; the word filter
        -- supplies a small, non-overlapping real-word vote at the end.
        local lexical_lookup_cache = {}
        for i = 1, math.min(#result, ranking_prior.lexical_candidate_limit) do
            local lexical_score = ranking_prior.lexical.score(
                ranking_prior.lexical_model, result[i].text, lexical_lookup_cache) *
                ranking_prior.lexical_prior_weight
            result[i].lexical_score = lexical_score
            result[i].score = result[i].score + lexical_score
        end
        table.sort(result, better)
    end
    learning.apply_source_ordering(raw, result)
    result.learning_affected = learning_affected
    result._completed_truncated = completed._truncated or false
    -- Display Top-K is not the probability pool. Retain the scored beam for
    -- evidence upgrades and empty-code confidence, including off-menu outputs.
    result._confidence_candidates = all_candidates
    for i = 1, #result do
        result[i]._raw = raw
        setmetatable(result[i], candidate_display_meta)
    end
    result.early_commit_evidence = {
        prefixes = {},
        proposal = "",
        proposal_share = 0.0,
        raw_lengths = {},
        neutral_incomplete_tail = false,
        merged_incomplete_tail = false,
        neutral_low_confidence = false,
        confidence_truncated = completed._truncated or false
    }
    if include_early_commit then
        result.early_commit_evidence = build_early_commit_evidence(
            raw,
            states,
            all_candidates,
            completed._truncated or false,
            required_text_prefix or "")
    end
    return result
end

local function prefix_evidence_equal(left, right)
    local left_prefixes = left.prefixes or {}
    local right_prefixes = right.prefixes or {}
    if #left_prefixes ~= #right_prefixes then
        return false
    end
    local right_by_key = {}
    for i = 1, #right_prefixes do
        right_by_key[right_prefixes[i].text .. state_separator ..
            tostring(right_prefixes[i].raw_length)] = right_prefixes[i]
    end
    for i = 1, #left_prefixes do
        local item = left_prefixes[i]
        local other = right_by_key[item.text .. state_separator ..
            tostring(item.raw_length)]
        if not other or other.boundary_closed ~= item.boundary_closed or
            math.abs((other.share or 0.0) - (item.share or 0.0)) > 1e-9 or
            math.abs((other.base_share or other.share or 0.0) - (item.base_share or item.share or 0.0)) > 1e-9 or
            math.abs((other.boundary_share or 0.0) - (item.boundary_share or 0.0)) > 1e-9 then
            return false
        end
    end
    if (left.merged_incomplete_tail or false) ~= (right.merged_incomplete_tail or false) or
        (left.neutral_low_confidence or false) ~= (right.neutral_low_confidence or false) then
        return false
    end
    return true
end

-- Compare behavior-bearing data, not cache implementation details. Off-menu
-- confidence and learning inhibition are just as observable as display Top-K.
local results_equal
do
local function paths_equal(left, right)
    while left and right do
        if left.raw_length ~= right.raw_length or left.text_length ~= right.text_length or
            left.text ~= right.text or left.prev2 ~= right.prev2 or left.prev1 ~= right.prev1 or
            left.lm1 ~= right.lm1 or left.lm2 ~= right.lm2 or
            left.lm3 ~= right.lm3 or left.lm4 ~= right.lm4 or
            left.lm_count ~= right.lm_count or left.score ~= right.score or
            (left.mass_score or left.score) ~= (right.mass_score or right.score) or
            (left.learning_score or 0) ~= (right.learning_score or 0) or
            (left.learning_potential or 0) ~= (right.learning_potential or 0) or
            (left.code_score or 0) ~= (right.code_score or 0) or
            (left.max_rank or 1) ~= (right.max_rank or 1) or
            (left.edge_count or 0) ~= (right.edge_count or 0) or
            (left.edge_primary_single or false) ~= (right.edge_primary_single or false) or
            (left.edge_code_length or 0) ~= (right.edge_code_length or 0) then
            return false
        end
        left, right = left.previous, right.previous
    end
    return left == nil and right == nil
end

local function candidates_equal(left, right, display)
    if #left ~= #right then return false end
    for i = 1, #left do
        local a, b = left[i], right[i]
        if a.text ~= b.text or (display and a.segmented ~= b.segmented) or
            a.score ~= b.score or
            (a.confidence_score or a.score) ~= (b.confidence_score or b.score) or
            ranking_prior.early_confidence(a) ~= ranking_prior.early_confidence(b) or
            (a.supplement_score or 0) ~= (b.supplement_score or 0) or
            (a.code_score or 0) ~= (b.code_score or 0) or
            (a.lexical_score or 0) ~= (b.lexical_score or 0) or
            (a.learning_score or 0) ~= (b.learning_score or 0) or
            (a.max_rank or 1) ~= (b.max_rank or 1) or
            (a.edge_count or 0) ~= (b.edge_count or 0) or
            not paths_equal(a.path, b.path) then
            return false
        end
    end
    return true
end

results_equal = function(left, right)
    if (left.learning_affected or false) ~= (right.learning_affected or false) or
        (left._completed_truncated or false) ~= (right._completed_truncated or false) or
        not candidates_equal(left, right, true) or
        not candidates_equal(left._confidence_candidates or {}, right._confidence_candidates or {}, false) then
        return false
    end
    local left_evidence = left.early_commit_evidence or {}
    local right_evidence = right.early_commit_evidence or {}
    if (left_evidence.proposal or "") ~= (right_evidence.proposal or "") or
        (left_evidence.proposal_share or 0.0) ~= (right_evidence.proposal_share or 0.0) or
        (left_evidence.confidence_truncated or false) ~= (right_evidence.confidence_truncated or false) or
        (left_evidence.neutral_incomplete_tail or false) ~= (right_evidence.neutral_incomplete_tail or false) or
        not prefix_evidence_equal(left_evidence, right_evidence) then
        return false
    end
    local left_raw_lengths = left_evidence.raw_lengths or {}
    local right_raw_lengths = right_evidence.raw_lengths or {}
    for text, raw_length in pairs(left_raw_lengths) do
        if right_raw_lengths[text] ~= raw_length then return false end
    end
    for text, raw_length in pairs(right_raw_lengths) do
        if left_raw_lengths[text] ~= raw_length then return false end
    end
    return true
end

end -- result-comparison helpers

-- Resolve one already-confirmed lattice edge from its recorded raw/text
-- boundaries.  Locked-prefix replay must rebuild every ranking feature that
-- ordinary expansion attached to that edge; otherwise adding a suffix would
-- silently change scores or rare-character protection at the lock boundary.
ranking_prior.resolve_locked_edge = function(raw, raw_start, raw_end, text)
    for i = 1, #lexicon_state.lengths do
        local code_length = lexicon_state.lengths[i]
        local code_end = raw_start + code_length
        if code_end <= raw_end then
            local candidates = lexicon_state.codes[raw:sub(raw_start + 1, code_end)]
            if candidates then
                local selected_rank, consumed_end = parse_selector(raw, code_end)
                if consumed_end == raw_end then
                    if selected_rank > 0 then
                        local candidate = candidates[selected_rank]
                        if candidate and candidate.t == text then
                            return candidate, selected_rank, code_length
                        end
                    else
                        -- A whole-input menu can lock a non-first candidate
                        -- without writing a selector into the raw stream.
                        for candidate_index = 1, #candidates do
                            if candidates[candidate_index].t == text then
                                return candidates[candidate_index], 0, code_length
                            end
                        end
                    end
                end
            end
        end
    end
    return nil
end

local function decode_full(raw_code, include_early_commit, required_text_prefix)
    ensure_lexicon(nil)
    local raw = normalize(raw_code)
    if raw == "" or not has_letter(raw) then
        return {}
    end
    local length = #raw
    local started = os.clock()
    local previous_affected = learning_affected
    learning_affected = false
    local states = new_states(length)
    expand_range(raw, states, 0, length)
    if correction.enabled then correction.full_states = states end
    local result = emit(
        raw,
        states,
        length,
        include_early_commit or false,
        required_text_prefix or "")
    record_decode(started)
    learning_affected = previous_affected
    return result
end

local function decode(raw_code, include_early_commit, required_text_prefix, locked)
    ensure_lexicon(nil)
    learning_affected = decode_cache.learning_affected or false
    local raw = normalize(raw_code)
    required_text_prefix = required_text_prefix or ""
    if locked then
        local prefix = normalize(locked.raw)
        if prefix == "" or raw:sub(1, #prefix) ~= prefix then return {} end
        local started = os.clock()
        local cache = locked_decode_cache
        local compatible = cache.prefix == prefix and cache.text == locked.text and
            cache.boundaries == locked.boundaries and cache.allow_duplicate == active_allow_duplicate_single
        learning_affected = compatible and cache.learning_affected or false
        if compatible and cache.raw == raw and cache.result and
            (not include_early_commit or (cache.includes_early_commit and cache.required == required_text_prefix)) then
            return cache.result
        end
        local states = compatible and cache.states or nil
        if states and cache.raw == raw then
            if cache.result then
                cache.result.early_commit_evidence = build_early_commit_evidence(raw, states,
                    cache.result._confidence_candidates, cache.result._completed_truncated, required_text_prefix)
                cache.includes_early_commit, cache.required = true, required_text_prefix
                record_decode(started)
                return cache.result
            end
        elseif states and #raw > #cache.raw and raw:sub(1, #cache.raw) == cache.raw then
            local old_n = #cache.raw
            for i = old_n + 1, #raw do states[i] = new_bucket() end
            local max_consume = lexicon_state.max_code_len + trailing_selector_span(raw)
            expand_range(raw, states, math.max(#prefix, old_n + 1 - max_consume), #raw, old_n)
        elseif states and #raw < #cache.raw and cache.raw:sub(1, #raw) == raw then
            for i = #raw + 1, #cache.raw do states[i] = nil end
        else
            states = nil
        end
        if not states then
            learning_affected = false
            states = new_states(#raw)
            -- Reconstruct confirmed boundaries and score their text as context,
            -- without re-searching or allowing an edge to cross the lock.
            local lm1, lm2, lm3, lm4, lm_count = ranking_prior.begin_search_history()
            local seed = { text = "", prev2 = BOS, prev1 = BOS,
                lm1 = lm1, lm2 = lm2, lm3 = lm3, lm4 = lm4, lm_count = lm_count,
                score = 0, mass_score = 0,
                max_rank = 1, supplement_state = 1, supplement_score = 0,
                code_score = 0,
                raw_length = 0, text_length = 0, text_char_count = 0, edge_count = 0 }
            local corrected_prefix = locked.boundaries:match("|([a-z;'0-9]+)$")
            local lookup_raw = corrected_prefix and (corrected_prefix .. raw:sub(#prefix + 1)) or raw
            for raw_boundary, text_boundary in locked.boundaries:gmatch("(%d+),(%d+);") do
                local r, t = tonumber(raw_boundary), tonumber(text_boundary)
                local edge_text = locked.text:sub(seed.text_length + 1, t)
                local candidate, selected_rank, code_length = ranking_prior.resolve_locked_edge(
                    lookup_raw, seed.raw_length, r, edge_text)
                -- Text-only Backspace can shorten an already confirmed
                -- multi-character edge while deliberately retaining its raw
                -- boundary (for example 团圆/cd -> 团/cd).  Such an opaque
                -- lock was valid before ranking priors existed, so replay it
                -- with legacy-neutral code evidence instead of rejecting the
                -- whole suffix. Exact surviving edges still recover their
                -- canonical-code and rare-character metadata.
                local chars = candidate and candidate_chars(candidate) or
                    utf_chars(edge_text)
                local protect_primary_rare =
                    ranking_prior.canonical_isolation_factor < 1.0
                local item = { text = locked.text:sub(1, t), previous = seed, edge_chars = chars,
                    correction_history = corrected_prefix ~= nil,
                    corrected_code = corrected_prefix and lookup_raw:sub(seed.raw_length + 1, r) or nil,
                    raw_length = r, text_length = t, edge_count = seed.edge_count + 1,
                    text_char_count = (utf8 and utf8.len and seed.text_char_count) and
                        seed.text_char_count + #chars or nil,
                    prev2 = seed.prev2, prev1 = seed.prev1,
                    lm1 = seed.lm1, lm2 = seed.lm2, lm3 = seed.lm3,
                    lm4 = seed.lm4, lm_count = seed.lm_count,
                    score = seed.score,
                    supplement_state = seed.supplement_state,
                    supplement_score = seed.supplement_score,
                    code_score = seed.code_score or 0,
                    -- A confirmed prefix keeps the historical neutral rank;
                    -- the user's lock, not its former menu rank, is decisive.
                    max_rank = 1,
                    edge_primary_single = candidate and protect_primary_rare and #chars == 1 and
                        (candidate.primary_single or selected_rank > 0),
                    edge_code_length = candidate and protect_primary_rare and code_length or nil }
                for _, ch in ipairs(chars) do
                    local probability
                    probability, item.lm1, item.lm2, item.lm3, item.lm4, item.lm_count =
                        ranking_prior.search_logp(item.lm1, item.lm2, item.lm3, item.lm4, item.lm_count,
                            item.prev2, item.prev1, ch)
                    item.score = item.score + probability + emitted_character_reward
                    if has_supplements then
                        local reward
                        item.supplement_state, reward = supplement.advance(supplement_matcher, item.supplement_state, ch)
                        item.score = item.score + reward
                        item.supplement_score = item.supplement_score + reward
                    end
                    item.prev2, item.prev1 = item.prev1, ch
                end
                -- 已确认前缀里的自造词边同样带加权，否则锁定重放和首次打分对不上
                -- （加权按编码判定，见 supplement.refresh）。
                if candidate and candidate.user then
                    local user_demoted = lexicon_state.user_demoted
                    local edge_code = raw:sub(seed.raw_length + 1, r)
                    if not (user_demoted and user_demoted[edge_code] and
                        user_demoted[edge_code][candidate.t]) then
                        item.score = item.score + supplement.user_word_reward
                        item.supplement_score = item.supplement_score +
                            supplement.user_word_reward
                    end
                end
                local code_reward_added = 0.0
                if candidate and ensure_kn() and ranking_prior.canonical_code_reward > 0.0 and
                    selected_rank == 0 and candidate.primary_single and #chars == 1 then
                    code_reward_added = ranking_prior.canonical_code_reward * code_length
                    item.code_score = item.code_score + code_reward_added
                end
                -- Preserve the original locked-replay operation order. Shape
                -- evidence is tracked separately and enters only final rank.
                item.mass_score = item.score - item.supplement_score -
                    (seed.learning_score or 0)
                local learned, potential, learning_early_bonus = learning.reward(
                    learning_index, learning_mode, raw, item.text, r, seed)
                if corrected_prefix then learned, potential, learning_early_bonus = 0, 0, 0 end
                item.learning_score, item.learning_potential = learned, potential
                item.learning_early_commit_bonus = learning_early_bonus
                item.score = item.score + learned - (seed.learning_score or 0)
                if learned > 0 or potential > 0 then learning_affected = true end
                seed = item
            end
            if seed.raw_length ~= #prefix or seed.text ~= locked.text then return {} end
            states[0] = new_bucket()
            add_state(states[#prefix], seed)
            expand_range(raw, states, #prefix, #raw)
        end
        local result = emit(raw, states, #raw, include_early_commit or false, required_text_prefix)
        locked_decode_cache = {prefix=prefix, text=locked.text, boundaries=locked.boundaries,
            allow_duplicate=active_allow_duplicate_single, raw=raw, states=states, result=result,
            includes_early_commit=include_early_commit or false, required=required_text_prefix,
            learning_affected=result.learning_affected or false}
        record_decode(started)
        return result
    end
    if raw == "" or not has_letter(raw) then
        decode_cache.raw = raw
        decode_cache.states = nil
        decode_cache.result = {}
        decode_cache.includes_early_commit = include_early_commit or false
        decode_cache.required_text_prefix = required_text_prefix
        decode_cache.allow_duplicate = active_allow_duplicate_single
        decode_cache.allow_short_key = lexicon_state.allow_short_key
        return decode_cache.result
    end
    if decode_cache.raw == raw and decode_cache.result and
        decode_cache.allow_duplicate == active_allow_duplicate_single and
        decode_cache.allow_short_key == lexicon_state.allow_short_key and
        (not include_early_commit or
         (decode_cache.includes_early_commit and
          decode_cache.required_text_prefix == required_text_prefix)) then
        return decode_cache.result
    end

    local length = #raw
    local started = os.clock()
    local states = nil
    local old_raw = decode_cache.raw
    local old_states = decode_cache.states
    if old_states and old_raw == raw and
        decode_cache.allow_duplicate == active_allow_duplicate_single and
        decode_cache.allow_short_key == allow_short_key then
        -- The translator normally cached this exact composition without
        -- confidence metadata. The processor may immediately request the same
        -- lattice with early-commit evidence before accepting the next key.
        -- Reuse the lattice; rebuilding a long composition here caused the
        -- visible pause after roughly forty uncommitted keys.
        -- Only evidence is missing/different. Keep final scoring, Top-K and
        -- lazily generated display strings for this exact generation.
        local result = decode_cache.result
        if result then
            result.early_commit_evidence = build_early_commit_evidence(
                raw, old_states, result._confidence_candidates,
                result._completed_truncated,
                required_text_prefix)
            decode_cache.includes_early_commit = true
            decode_cache.required_text_prefix = required_text_prefix
            record_decode(started)
            return result
        end
        states = old_states
    elseif old_states and type(old_raw) == "string" and old_raw ~= "" and
        decode_cache.allow_short_key == allow_short_key then
        local old_n = #old_raw
        -- Whole-input rewards/eligibility depend on the *current* end of input.
        -- TXT tables may have more than four letters; a rank selector can also
        -- extend one whole-input edge. Rebuild while either generation could
        -- be such an edge, including after deleting part of a numeric selector.
        local max_code = lexicon_state.max_code_len
        if old_n <= max_code + trailing_selector_span(old_raw) or
            length <= max_code + trailing_selector_span(raw) then
            states = nil
        elseif length > old_n and raw:sub(1, old_n) == old_raw then
            local max_consume = lexicon_state.max_code_len + trailing_selector_span(raw)
            local from_pos = math.max(0, old_n + 1 - max_consume)
            states = old_states
            for index = old_n + 1, length do
                states[index] = new_bucket()
            end
            expand_range(raw, states, from_pos, length, old_n)
        elseif length < old_n and old_raw:sub(1, length) == raw then
            states = old_states
            for index = length + 1, old_n do
                states[index] = nil
            end
        end
    end

    if not states then
        learning_affected = false
        states = new_states(length)
        expand_range(raw, states, 0, length)
    end

    local result = emit(
        raw,
        states,
        length,
        include_early_commit or false,
        required_text_prefix)
    decode_cache.raw = raw
    decode_cache.states = states
    decode_cache.result = result
    decode_cache.learning_affected = result.learning_affected or false
    decode_cache.includes_early_commit = include_early_commit or false
    decode_cache.required_text_prefix = required_text_prefix
    decode_cache.allow_duplicate = active_allow_duplicate_single
    decode_cache.allow_short_key = lexicon_state.allow_short_key
    record_decode(started)
    return result
end

function correction.rank_candidates(candidates, penalty)
    local ranked = {}
    for i, source in ipairs(candidates) do
        local item = {}
        for k, v in pairs(source) do item[k] = v end
        item.score = item.correction_base_score - penalty * item.correction_count
        setmetatable(item, candidate_display_meta)
        ranked[i] = item
    end
    table.sort(ranked, state_better_score_first)
    if ranking_prior.lexical_model and ranking_prior.lexical_prior_weight > 0 then
        local lookups = {}
        for i = 1, math.min(#ranked, ranking_prior.lexical_candidate_limit) do
            local item = ranked[i]
            item.lexical_score = ranking_prior.lexical.score(ranking_prior.lexical_model, item.text, lookups) *
                ranking_prior.lexical_prior_weight
            item.score = item.score + item.lexical_score
        end
    end
    return ranked
end

-- The lattice is independent of the required display prefix. Keep only the
-- latest filtered/reranked view, and memoize terminal evaluations in this one
-- generation. Prefix refreshes share its EOS quota; they never start a search.
function correction.publish(cache, exact, locked, required)
    required = required or ""
    if cache.required ~= required or not cache.candidates then
        local candidates = {}
        for _, path in ipairs(cache.terminal) do
            local tail = path.text:sub(#(locked and locked.text or "") + 1)
            if correction.has_two_han(tail) and path.text:sub(1, #required) == required then
                local item = cache.evaluated[path]
                if item == nil then
                    item = false
                    if correction.reserve(path.correction_count, 1, cache.work) then
                        item = evaluate_state(path)
                        item.correction_count = path.correction_count
                        item.correction_base_score = item.score + correction.search_penalty * path.correction_count
                        item.corrected_raw = correction.corrected_raw(cache.raw, path)
                        item._raw = cache.raw
                        setmetatable(item, candidate_display_meta)
                    end
                    cache.evaluated[path] = item
                end
                if item then candidates[#candidates + 1] = item end
            end
        end
        cache.required, cache.unranked = required, candidates
        cache.candidates = correction.rank_candidates(candidates, correction.penalty)
    end
    cache.exact, cache.incomplete = exact, cache.work.exhausted
    if correction.diagnostics_enabled and cache.incomplete and not cache.exhaustion_counted then
        correction.stats.exhaustions = correction.stats.exhaustions + 1
        cache.exhaustion_counted = true
    end
    correction.last_work = {one=cache.work.used[1], two=cache.work.used[2],
        limit=cache.work.limit, incomplete=cache.incomplete, from=cache.from,
        reused_through=cache.reused_through, complete_through=cache.complete_through}
    return correction.result(exact, cache.candidates, candidate_limit, cache.incomplete)
end

function correction.finish(raw, exact, exact_states, locked, required, full)
    local floor = locked and #locked.raw or 0
    local suffix = raw:sub(floor + 1)
    local _, letters = suffix:gsub("[a-z]", "")
    if not correction.enabled or letters < 4 or not exact_states or not ensure_kn() then return exact end
    local identity = (locked and (locked.raw .. "\t" .. locked.text .. "\t" .. locked.boundaries) or "") ..
        "\tv3:" .. correction.profile .. ":" .. correction.penalty .. ":" .. correction.margin ..
        ":" .. correction.search_penalty .. ":" .. correction.epoch .. ":" .. model_generation
    local cache = full and {} or correction.cache
    local states, from = nil, floor
    if cache.identity == identity and cache.raw == raw then
        if correction.diagnostics_enabled then correction.stats.cache_hits=correction.stats.cache_hits+1 end
        return correction.publish(cache, exact, locked, required)
    end
    local minimum_end=-1
    local reused_through
    if cache.identity == identity and cache.raw and #cache.raw > lexicon_state.max_code_len and
        #raw > lexicon_state.max_code_len and cache.raw:sub(1, floor) == raw:sub(1, floor) then
        if cache.incomplete then
            -- Never reuse a truncated bucket. All incoming edges at/before
            -- the first denied source position were completed. Keep only that
            -- prefix and replay every edge crossing its boundary. Selectors
            -- remain on the conservative rebuild path.
            if raw:match("^[a-z]+$") and cache.raw:match("^[a-z]+$") then
                local common = floor
                while common < math.min(#raw, #cache.raw) and
                    raw:byte(common + 1) == cache.raw:byte(common + 1) do common = common + 1 end
                local safe = common
                if common < math.min(#raw, #cache.raw) then
                    safe = math.max(floor, common - lexicon_state.max_code_len)
                end
                safe = math.min(safe, cache.complete_through or floor)
                if safe > floor then
                    states = {}
                    for i=0,#raw do states[i]=i<=safe and cache.states[i] or new_bucket() end
                    minimum_end, reused_through = safe, safe
                    from = math.max(floor, safe + 1 - lexicon_state.max_code_len)
                    if correction.diagnostics_enabled then
                        correction.stats.prefix_reuses = correction.stats.prefix_reuses + 1
                    end
                end
            end
        elseif #raw > #cache.raw and raw:sub(1, #cache.raw) == cache.raw then
            states = cache.states
            from = math.max(floor, #cache.raw + 1 - lexicon_state.max_code_len - trailing_selector_span(raw))
            for i = #cache.raw + 1, #raw do states[i] = new_bucket() end
            minimum_end=#cache.raw
        elseif #raw < #cache.raw and cache.raw:sub(1, #raw) == raw then
            states = cache.states
            for i = #raw + 1, #cache.raw do states[i] = nil end
            from = #raw
        elseif not raw:find("[;'0-9]") and not cache.raw:find("[;'0-9]") then
            -- A letter-only edit can reuse the unchanged prefix. Rewind a full
            -- code before the edit and replay every edge crossing that boundary.
            local common=floor
            while common<math.min(#raw,#cache.raw) and
                raw:byte(common+1)==cache.raw:byte(common+1) do common=common+1 end
            local safe=math.max(floor,common-lexicon_state.max_code_len)
            states={}
            for i=0,#raw do states[i]=i<=safe and cache.states[i] or new_bucket() end
            minimum_end=safe
            from=math.max(floor,safe+1-lexicon_state.max_code_len)
        end
    end
    if not states then
        states = {}
        for i = 0, #raw do states[i] = new_bucket() end
    end
    local work=correction.begin(exact_states)
    local started=correction.diagnostics_enabled and os.clock()
    local ok, failure = pcall(expand_range, raw, states, from, #raw, minimum_end)
    correction.searching = nil
    work.position = nil
    if not ok then correction.cache = {}; error(failure, 0) end
    cache = {raw=raw, identity=identity, states=states, work=work,
        terminal=correction.current(states[#raw], nil, #raw), evaluated={},
        from=from, reused_through=reused_through,
        complete_through=math.max(minimum_end, work.first_incomplete_position or #raw)}
    local result = correction.publish(cache, exact, locked, required)
    if correction.diagnostics_enabled then
        correction.stats.seconds=correction.stats.seconds+os.clock()-started
    end
    if not full then correction.cache = cache end
    return result
end

do
    local exact_decode, exact_full = decode, decode_full
    decode = function(raw, early, required, locked)
        if correction.enabled then
            local previous = (locked and locked_decode_cache or decode_cache).raw
            local normalized = normalize(raw)
            -- A cold lattice with a rank suffix has no terminal bucket before
            -- that suffix. Dropping it must reconstruct the newly exposed edge.
            if previous and #normalized < #previous and previous:sub(1,#normalized) == normalized and
                (trailing_selector_span(previous) > 0 or trailing_selector_span(normalized) > 0) then
                reset_decode_cache()
            end
        end
        local result = exact_decode(raw, early, required, locked)
        if not correction.enabled then return result end
        return correction.finish(normalize(raw), result,
            locked and locked_decode_cache.states or decode_cache.states, locked, required, false)
    end
    decode_full = function(raw, early, required)
        local result = exact_full(raw, early, required)
        if not correction.enabled then return result end
        return correction.finish(normalize(raw), result, correction.full_states, nil, required, true)
    end
end

-- A model read can fail after push_input has already changed the composition.
-- Retry the entire decode with one coherent no-model scoring policy, never just
-- substitute zero for a failed probability in a partially scored lattice.
-- Non-model/programming errors still propagate normally.
local function guarded_decode(operation)
    return function(...)
        local ok, result = pcall(operation, ...)
        if ok then return result end
        if result ~= model_failure then error(result, 0) end
        kn_load_error = "runtime n-gram failure: " .. model_failure.reason
        close_model()
        model_generation = model_generation + 1
        clear_model_dependent_caches()
        if log and type(log.error) == "function" then
            pcall(log.error, "tiger_sentence: " .. kn_load_error .. "; using no-model fallback")
        end
        return operation(...)
    end
end

decode = guarded_decode(decode)
decode_full = guarded_decode(decode_full)

local function trim_segmented_after_raw_prefix(segmented, raw_prefix_length)
    if not segmented or segmented == "" or raw_prefix_length <= 0 then
        return segmented or ""
    end
    local raw_count = 0
    local index = 1
    while index <= #segmented and raw_count < raw_prefix_length do
        if segmented:sub(index, index) ~= " " then
            raw_count = raw_count + 1
        end
        index = index + 1
    end
    while index <= #segmented and segmented:sub(index, index) == " " do
        index = index + 1
    end
    return index <= #segmented and segmented:sub(index) or ""
end

local function find_raw_length_for_text(text, candidates)
    local text_length = #text
    for i = 1, #candidates do
        local candidate = candidates[i]
        if candidate.text:sub(1, text_length) == text then
            local state = candidate.path
            while state do
                if state.text_length == text_length then
                    return state.raw_length
                end
                state = state.previous
            end
        end
    end
    return 0
end

-- Independent per-(text prefix, raw boundary) trackers, mirroring
-- InputMethodEngine.TryAutoCommitSentencePrefix.
local function find_prefix_evidence(prefixes, text, raw_length)
    if prefixes._by_boundary then
        local boundary = prefixes._by_boundary[raw_length]
        return boundary and boundary[text] or nil
    end
    -- Plain arrays remain supported for external fixtures and old callers.
    for i = 1, #prefixes do
        if prefixes[i].text == text and prefixes[i].raw_length == raw_length then
            return prefixes[i]
        end
    end
    return nil
end

local function common_text_prefix(left, right)
    return utf_common_prefix(left, right)
end

local function prefix_extends(left, right)
    return left:sub(1, #right) == right or right:sub(1, #left) == left
end

local function prefix_contradicted(tracker, prefixes)
    if #prefixes == 0 then
        return false
    end
    local self = find_prefix_evidence(prefixes, tracker.text, tracker.raw_length)
    local self_share = self and self.share or 0.0
    for i = 1, #prefixes do
        local prefix = prefixes[i]
        if prefix.text ~= "" and prefix.text ~= tracker.text and
            not prefix_extends(prefix.text, tracker.text) then
            local shared_stem = common_text_prefix(prefix.text, tracker.text)
            if shared_stem ~= "" and #shared_stem < #tracker.text then
                if self == nil or prefix.share > self_share then
                    return true
                end
            end
        end
    end
    return false
end

local function prefix_belongs_to_visible(prefix, visible)
    local index = visible._prefix_membership
    if not index then
        index = {}
        for i = 1, #visible do
            local candidate = visible[i]
            local state = candidate.path
            while candidate.text and state do
                local text = state.text
                if text == nil and type(state.text_length) == "number" and
                    state.text_length >= 0 and state.text_length <= #candidate.text then
                    text = candidate.text:sub(1, state.text_length)
                end
                if text and candidate.text:sub(1, #text) == text then
                    local boundary = index[state.raw_length]
                    if not boundary then boundary = {}; index[state.raw_length] = boundary end
                    boundary[text] = true
                end
                state = state.previous
            end
        end
        -- A decoded generation has immutable text/path boundaries. Display
        -- materialization only adds formatting fields, never changes membership.
        visible._prefix_membership = index
    end
    local boundary = index[prefix.raw_length]
    return boundary and boundary[prefix.text] or false
end

local function retain_trackers_without_counting(trackers, prefixes, reset_maturity)
    local next_trackers = {}
    for key, tracker in pairs(trackers) do
        local current = find_prefix_evidence(prefixes, tracker.text, tracker.raw_length)
        if current and not prefix_contradicted(tracker, prefixes) then
            tracker.gap_count = tracker.gap_count + 1
            if tracker.gap_count <= early_commit_maximum_neutral_gap then
                tracker.last_share = current.share
                if reset_maturity then
                    tracker.evidence_count = 0
                    tracker.strong_count = 0
                end
                next_trackers[key] = tracker
            end
        end
    end
    return next_trackers
end

local function tracker_better(left, right)
    local left_chars = left.text_char_count or utf_length(left.text)
    local right_chars = right.text_char_count or utf_length(right.text)
    if left_chars ~= right_chars then
        return left_chars > right_chars
    end
    if left.last_share ~= right.last_share then
        return left.last_share > right.last_share
    end
    return left.raw_length < right.raw_length
end

-- Retained lookahead must be compared after the same number of emitted text
-- elements, not after the same raw boundary. For example, committing 有 at nv
-- must also wait until the one-element alternative 郁 at nvt has K raw keys of
-- suffix evidence. A second edge such as nv|tah must not delay a one-element
-- commit, because it has already emitted two text elements.
local function competing_boundary_end(
    raw, committed_raw_length, proposed_raw_length, target_text_elements)
    if type(raw) ~= "string" or proposed_raw_length <= committed_raw_length or
        committed_raw_length < 0 or proposed_raw_length > #raw or
        type(target_text_elements) ~= "number" or target_text_elements < 1 then
        return proposed_raw_length
    end
    local reachable = {[committed_raw_length] = {[0] = true}}
    local furthest = proposed_raw_length
    for start = committed_raw_length, #raw - 1 do
        local counts = reachable[start]
        if counts then
            local maximum = math.min(lexicon_state.max_code_len, #raw - start)
            for length = 1, maximum do
                local finish = start + length
                local entries = lexicon_state.codes[raw:sub(start + 1, finish)]
                if entries then
                    for count in pairs(counts) do
                        for index = 1, #entries do
                            local next_count = count + utf_length(entries[index].t)
                            if next_count == target_text_elements then
                                furthest = math.max(furthest, finish)
                            elseif next_count < target_text_elements then
                                local next_counts = reachable[finish]
                                if not next_counts then
                                    next_counts = {}
                                    reachable[finish] = next_counts
                                end
                                next_counts[next_count] = true
                            end
                        end
                    end
                end
            end
        end
    end
    return furthest
end

local function has_selection_suffix(raw)
    return raw and raw:find("[;'0-9]") ~= nil
end

local function implicit_rank_allowed(candidate, raw, continuation_after_auto_commit)
    if not continuation_after_auto_commit then
        return true
    end
    -- Segmented paths already passed decoder eligibility. Do not discard
    -- legal duplicate singles when empty-code commit fixes an earlier prefix.
    local previous = candidate.path and candidate.path.previous
    return has_selection_suffix(raw) or (candidate.max_rank or 1) <= 1 or
        (active_allow_duplicate_single and previous and (previous.text or "") ~= "")
end

local function strong_empty_code_candidate(candidate, eligible, visible_top, pool_truncated)
    -- Confidence shares computed over a truncated pool are not trustworthy;
    -- Windows requires ConfidenceTruncated == false for the strong accept.
    if pool_truncated then
        return false
    end
    if not visible_top or candidate.text ~= visible_top.text then
        return false
    end
    local max_score = eligible[1].confidence_score or eligible[1].score
    for i = 2, #eligible do
        local score = eligible[i].confidence_score or eligible[i].score
        if score > max_score then
            max_score = score
        end
    end
    local total = 0
    local candidate_mass = 0
    for i = 1, #eligible do
        local mass = math.exp(
            (eligible[i].confidence_score or eligible[i].score) - max_score)
        total = total + mass
        if eligible[i] == candidate then
            candidate_mass = candidate_mass + mass
        end
    end
    return total > 0 and candidate_mass / total >= ranking_prior.empty_code_strong_share
end

-- Mirrors InputMethodEngine.GetEmptyCodeAutoCommitCandidate: accept exactly
-- one group-eligible candidate, or a group-eligible visible top whose
-- untruncated confidence share reaches the strong threshold.
local function capture_empty_code_candidate(full_before, committed_text, locked)
    local decoded = decode(full_before, false, committed_text, locked)
    if #decoded == 0 or decoded.learning_affected or decoded.correction_incomplete or (decoded[1].correction_count or 0) > 0 then
        return nil
    end
    local visible_top = decoded[1]
    local restrict = not has_selection_suffix(full_before)
    local function is_eligible(candidate)
        local previous = candidate.path and candidate.path.previous
        return not restrict or (candidate.max_rank or 1) <= 1 or
            (active_allow_duplicate_single and
             ((previous and (previous.text or "") ~= "") or
              (utf_length(candidate.text) == 1 and
               #normalize(full_before) >= lexicon_state.auto_select_min_code_length)))
    end
    -- Preserve the displayed choice, but assess its confidence against all
    -- group-eligible beam outputs rather than just the visible twenty.
    local first
    for i = 1, #decoded do
        if is_eligible(decoded[i]) then first = decoded[i]; break end
    end
    if not first then return nil end
    local eligible = {}
    for _, candidate in ipairs(decoded._confidence_candidates or decoded) do
        if is_eligible(candidate) then eligible[#eligible + 1] = candidate end
    end
    if not first.text or first.text == "" or
        first.text:sub(1, #committed_text) ~= committed_text or
        #first.text <= #committed_text then
        return nil
    end
    local pool_truncated =
        (decoded.early_commit_evidence or {}).confidence_truncated or false
    if #eligible > 1 and
        not strong_empty_code_candidate(first, eligible, visible_top, pool_truncated) then
        return nil
    end
    local previous = first.path and first.path.previous
    return {
        candidate_text = first.text,
        requires_uniqueness_check = #eligible == 1,
        committed_text = committed_text,
        base_raw_length = #full_before,
        last_segment_start = previous and previous.raw_length or 0
    }
end

local function cycle_candidate_highlight(context, step, explicit)
    if not context:has_menu() then return false end
    local composition = context.composition
    if not composition or composition:empty() then return false end
    local segment = composition:back()
    local menu = segment and segment.menu
    if not menu then return false end
    -- candidate_count() is only the materialized prefix of a lazy Rime menu.
    -- Our translator emits at most candidate_limit items: prepare that bounded
    -- list before deciding where cyclic navigation should wrap.
    local count = type(menu.prepare) == "function"
        and menu:prepare(candidate_limit) or menu:candidate_count()
    if not count or count <= 0 then return false end
    local selected = segment.selected_index or 0
    local target = features.first_choice_selection and not explicit and (step < 0 and count - 1 or 0) or (selected + step) % count
    -- Highlight changes only the active index. Context:select(), by contrast,
    -- selects the candidate and may commit a whole-composition sentence.
    if type(context.highlight) == "function" and context:highlight(target) then
        return true
    end
    -- Compatibility fallback for a librime build predating Context::Highlight.
    -- librime-lua exposes Segment.selected_index as a writable field.
    segment.selected_index = target
    return segment.selected_index == target
end

reset_decode_cache = function()
    correction.epoch=correction.epoch+1
    correction.cache = {}
    correction.full_states = nil
    locked_decode_cache = {}
    learning_affected = false
    decode_cache.raw = nil
    decode_cache.states = nil
    decode_cache.result = nil
    decode_cache.learning_affected = false
    decode_cache.includes_early_commit = false
    decode_cache.required_text_prefix = ""
    decode_cache.allow_duplicate = active_allow_duplicate_single
    decode_cache.allow_short_key = lexicon_state.allow_short_key
end

function correction.set_enabled(enabled)
    enabled = enabled == true
    if enabled ~= correction.enabled then correction.enabled = enabled; reset_decode_cache() end
end

function correction.set_level(level)
    assert(level == "off" or correction.level_penalties[level], "unknown correction level")
    local enabled = level ~= "off"
    local penalty = correction.level_penalties[level] or correction.level_penalties.medium
    correction.level = level
    if correction.enabled ~= enabled or correction.penalty ~= penalty then
        correction.enabled, correction.penalty = enabled, penalty
        reset_decode_cache()
    end
end

function correction.sync(context)
    if context and type(context.get_option) == "function" then
        correction.set_level(correction.context_level(context))
    end
end

local function set_allow_duplicate_single(context)
    correction.sync(context)
    -- The numeric setting is the single source of truth. Keep the derived
    -- boolean in the historical learning mode identity without a new namespace.
    return active_allow_duplicate_single
end

-- Replace the live composition with one atomic input mutation. clear() plus
-- push_input() emits an intermediate empty-composition notification that some
-- frontends render as a one-frame flash; assigning context.input triggers a
-- single change event carrying the final raw code. The set_input method hook
-- exists for tests; the clear+push fallback covers frontends whose context
-- does not accept direct input assignment.
-- The private leading marker keeps a text-only preedit alive in Rime. It is
-- never decoder input or candidate/preedit output.
local function buffered_text(context)
    return context:get_property(state_keys.buffered) or ""
end

local function live_input(context)
    local value = context.input or ""
    if buffered_text(context) ~= "" and value:sub(1, 1) == "~" then return value:sub(2) end
    return value
end

local function restore_composition_input(context, value)
    if value == "" and buffered_text(context) == "" then
        context:clear()
        return
    end
    if buffered_text(context) ~= "" then value = "~" .. value end
    if context.input == value and buffered_text(context) ~= "" and
        type(context.refresh_non_confirmed_composition) == "function" then
        -- Text-only deletion changes the prefix but leaves raw input as "~".
        -- Rime otherwise reuses that segment's old menu/preedit translation.
        -- Invalidate the translation without clearing the live composition.
        if context:refresh_non_confirmed_composition() then return end
    end
    if type(context.set_input) == "function" then
        context:set_input(value)
        return
    end
    local ok = pcall(function()
        context.input = value
    end)
    if ok and context.input == value then
        return
    end
    context:clear()
    if value ~= "" then
        context:push_input(value)
    end
end

-- Rime uses a byte offset in the raw input, not an index in displayed text.
-- Old frontend/test contexts without caret_pos retain end-append behaviour.
local function input_caret(context)
    local length = #live_input(context)
    local caret = context.caret_pos
    if type(caret) ~= "number" then return length end
    if buffered_text(context) ~= "" then caret = caret - 1 end
    return math.max(0, math.min(length, math.floor(caret)))
end

-- 提前上屏 / buffered 提交绕过 filters 管线；开启繁体档时复用原生 C++ OpenCC 转换，
-- 使用全局表以不占用主 chunk 的 200 local 上限。
early_opencc_state = early_opencc_state or {
    instances = {},
    configs = {
        s2t = "ts_s2t.json",
        s2hk = "ts_s2hk.json",
        s2tw = "ts_s2tw.json",
    },
    order = { "s2t", "s2hk", "s2tw" },
}
function early_opencc_state.convert(context, text)
    if not text or text == "" or not context or type(context.get_option) ~= "function" then
        return text
    end
    local cfg
    for _, opt in ipairs(early_opencc_state.order) do
        if context:get_option(opt) then
            cfg = early_opencc_state.configs[opt]
            break
        end
    end
    if not cfg then return text end
    local inst = early_opencc_state.instances[cfg]
    if inst == nil then
        local retry = early_opencc_state.retry_after
        if not retry then
            retry = {}
            early_opencc_state.retry_after = retry
        end
        local now = os.time()
        if now < (retry[cfg] or 0) then return text end
        if type(Opencc) == "function" then
            local ok, obj = pcall(Opencc, cfg)
            if ok and obj then
                inst = obj
                early_opencc_state.instances[cfg] = inst
                retry[cfg] = nil
            else
                -- 刚部署完 OpenCC 词典可能尚未就绪，不永久缓存失败，5 秒后允许重试。
                retry[cfg] = now + 5
                return text
            end
        else
            retry[cfg] = now + 5
            return text
        end
    end
    if not inst then return text end
    local ok, converted = pcall(function() return inst:convert(text) end)
    if ok and type(converted) == "string" and converted ~= "" then
        return converted
    end
    return text
end

local function submit_early(env, state, selected, commit)
    local context = env.engine.context
    if context:get_option("tiger_sentence_early_commit_to_preedit") or (state.buffered_text or "") ~= "" then
        state.buffered_text = (state.buffered_text or "") .. commit
        -- Confirmed text must never be resegmented. Keeping an opaque consumed
        -- raw boundary also lets Backspace edit inside a multi-character word.
        state.locks = {{raw=state.committed_raw, text=state.committed_text,
            boundaries=tostring(#state.committed_raw)..","..tostring(#state.committed_text)..";"}}
        save_sentence_state(context, state, env)
    else
        env.engine:commit_text(early_opencc_state.convert(context, commit))
        learning_submit(env, selected, commit, commit)
    end
end

local function invalidate_edit_state(context, state, env, first_changed, full_length, deleted_tail)
    local previous_lock = active_lock(state)
    state.tab_pending = false
    state.selection_explicit, state.first_choice_eligible = false, false
    state.trackers = {}
    state.last_seen_raw = ""
    state.empty_code_pending = nil
    -- Editing a locked but uncommitted range invalidates that lock and every
    -- subsequent one. Reaching its boundary by deletion also unlocks it.
    -- Never discard a lock for text already committed to the application.
    while active_lock(state) and #active_lock(state).raw > #state.committed_raw and
        (first_changed < #active_lock(state).raw or
         full_length <= #active_lock(state).raw) do
        table.remove(state.locks)
    end
    save_sentence_state(context, state, env)
    -- A trailing letter cannot change any earlier selector or locked edge.
    -- Keep the existing lattice only for the exact, still-active lock/raw
    -- generation. decode() can then shrink its buckets and rescore the end.
    -- Learning-affected generations retain the conservative rebuild: the
    -- cumulative inhibition flag can include an edge in the deleted tail.
    local cache = locked_decode_cache
    local lock = active_lock(state)
    local reuse_tail = deleted_tail and deleted_tail:match("^[a-z]$") and
        first_changed == full_length and lock and lock == previous_lock and
        cache.states and not cache.learning_affected and
        cache.raw == normalize(state.committed_raw .. live_input(context)) and
        #cache.raw == full_length + 1 and cache.prefix == normalize(lock.raw) and
        cache.text == lock.text and cache.boundaries == lock.boundaries and
        cache.allow_duplicate == active_allow_duplicate_single
    if not reuse_tail then reset_decode_cache() end
end

local function get_min_retained_raw_length(env)
    local schema = env and env.engine and env.engine.schema
    local config = schema and schema.config
    if not config then
        return 0
    end
    local ok, value = pcall(function()
        return config:get_int("tiger_sentence/min_retained_raw_length")
    end)
    if ok and type(value) == "number" and value >= 0 then
        return math.floor(value)
    end
    return 0
end

-- Mirror InputMethodEngine.IsTextEndingWithDigit: both half- and
-- full-width digits arm the decimal-point follow-up.
local function ends_with_digit(text)
    if not text or text == "" then
        return false
    end
    local chars = utf_chars(text)
    local last = chars[#chars]
    return last:match("^[0-9]$") ~= nil or last:match("^\xEF\xBC[\x90-\x99]") ~= nil
end

-- Standalone modifier key events must not consume the armed decimal point.
local function is_modifier_repr(repr)
    return repr:match("^Shift") ~= nil or
        repr:match("^Control") ~= nil or
        repr:match("^Alt") ~= nil or
        repr:match("^Super") ~= nil or
        repr:match("^Meta") ~= nil or
        repr:match("^Caps_Lock$") ~= nil or
        repr:match("^Num_Lock$") ~= nil or
        repr:match("^ISO_Level") ~= nil or
        repr == "Mode_switch"
end

local function try_empty_code_commit(env, state, full_before, appended_letter)
    local context = env.engine.context
    -- With key correction enabled, an exact-code dead end may be a typo.
    -- Never commit it or even evaluate the empty-code proposal: a later key
    -- can still expose the intended correction. Probabilistic early commit
    -- and explicit selections have separate, unchanged paths.
    if correction.enabled or not context:get_option("tiger_sentence_early_commit") or state.suspended then
        state.empty_code_pending = nil
        save_transient_state(context, state, env)
        return false
    end
    if synchronize_model_state(state) then
        save_transient_state(context, state, env)
        return false
    end
    local generation = model_generation
    local pending = state.empty_code_pending or
        capture_empty_code_candidate(full_before, state.committed_text, active_lock(state))
    if generation ~= model_generation then
        synchronize_model_state(state)
        save_transient_state(context, state, env)
        return false
    end
    local full_raw = state.committed_raw .. live_input(context)
    -- push_input inserts at the caret. Even callers other than processor must
    -- not turn a middle insertion (or a reentrant edit) into an imagined append.
    if full_raw ~= full_before .. appended_letter or
        input_caret(context) ~= #live_input(context) then
        state.empty_code_pending = nil
        save_transient_state(context, state, env)
        return false
    end
    state.empty_code_pending = pending

    if not pending then
        save_transient_state(context, state, env)
        return false
    end

    if has_complete_candidate(full_raw, state.committed_text, nil, false, active_lock(state)) then
        state.empty_code_pending = nil
        save_transient_state(context, state, env)
        return false
    end
    if not pending or
        pending.committed_text ~= state.committed_text or
        pending.base_raw_length < 0 or
        pending.base_raw_length >= #full_raw or
        pending.last_segment_start < 0 or
        pending.last_segment_start >= #full_raw then
        state.empty_code_pending = nil
        save_transient_state(context, state, env)
        return false
    end

    local extended_last_segment = full_raw:sub(pending.last_segment_start + 1)
    if lexicon_state.proper_code_prefixes[extended_last_segment] then
        save_transient_state(context, state, env)
        return false
    end

    local required_retain = get_min_retained_raw_length(env)
    local pending_commit = pending.candidate_text:sub(#pending.committed_text + 1)
    local protected_boundary = competing_boundary_end(
        full_raw, #state.committed_raw, pending.base_raw_length, utf_length(pending_commit))
    if required_retain > 0 and #full_raw - protected_boundary < required_retain then
        save_transient_state(context, state, env)
        return false
    end

    if pending.requires_uniqueness_check and has_complete_candidate(
        full_raw:sub(1, pending.base_raw_length), pending.committed_text,
        pending.candidate_text, true, active_lock(state)) then
        state.empty_code_pending = nil
        save_transient_state(context, state, env)
        return false
    end
    local commit = pending.candidate_text:sub(#pending.committed_text + 1)
    local retained_raw = full_raw:sub(pending.base_raw_length + 1)
    -- Preserve the committed prefix as decoder context. Restarting from only
    -- retained_raw makes the following sentence decode locally and can
    -- stabilize a plausible continuation that disagrees with the text which
    -- has already been committed.
    state.committed_text = pending.candidate_text
    state.committed_raw = full_raw:sub(1, pending.base_raw_length)
    state.last_auto_commit_raw_length = pending.base_raw_length
    state.trackers = {}
    state.last_seen_raw = ""
    state.suspended = false
    state.empty_code_pending = nil
    state.continuation_after_auto_commit = true
    submit_early(env, state, {text=pending.candidate_text, path={raw_length=pending.base_raw_length}}, commit)
    if ends_with_digit(commit) then
        env._tiger_sentence_dot_armed = true
    end
    save_sentence_state(context, state, env)
    reset_decode_cache()
    restore_composition_input(context, retained_raw)
    return true
end

local function reset_early_evidence(state)
    state.trackers = {}
    state.last_seen_raw = ""
end

local function auto_commit_matches_visible_top(visible_top, text)
    return visible_top == nil or
        visible_top:sub(1, #text) == text
end

local function try_commit_mature_prefix(env, state, evidence_raw, visible_top)
    local configured = get_min_retained_raw_length(env)
    local retain = configured > 0
        and math.max(early_commit_retained_raw_length, configured)
        or early_commit_retained_raw_length
    local selected = nil
    for _, tracker in pairs(state.trackers) do
        if (tracker.evidence_count >= early_commit_required_evidence or
            tracker.strong_count >= early_commit_required_strong) and
            tracker.raw_length > #state.committed_raw and
            tracker.raw_length <= #evidence_raw and
            #evidence_raw - competing_boundary_end(
                evidence_raw, #state.committed_raw, tracker.raw_length,
                (tracker.text_char_count or utf_length(tracker.text)) -
                    utf_length(state.committed_text)) >= retain and
            #tracker.text > #state.committed_text and
            tracker.text:sub(1, #state.committed_text) == state.committed_text and
            auto_commit_matches_visible_top(visible_top, tracker.text) then
            if not selected or tracker_better(tracker, selected) then
                selected = tracker
            end
        end
    end
    if not selected or
        #evidence_raw - state.last_auto_commit_raw_length <
            early_commit_retained_raw_length then
        return false
    end
    local commit = selected.text:sub(#state.committed_text + 1)
    if utf_length(commit) < 1 then
        return false
    end
    local context = env.engine.context
    state.committed_text = selected.text
    state.committed_raw = evidence_raw:sub(1, selected.raw_length)
    state.last_auto_commit_raw_length = selected.raw_length
    -- Probabilistic early commit chooses a boundary from complete sentence
    -- paths that have already competed in the language model. Keep those
    -- paths eligible after committing their common prefix; the stricter
    -- first-rank-only continuation rule is only for empty-code commit.
    state.continuation_after_auto_commit = false
    reset_early_evidence(state)
    save_sentence_state(context, state, env)
    submit_early(env, state, {text=selected.text, path={raw_length=selected.raw_length}}, commit)
    if ends_with_digit(commit) then
        env._tiger_sentence_dot_armed = true
    end
    restore_composition_input(context, evidence_raw:sub(selected.raw_length + 1))
    return true
end

local function try_early_commit(env)
    local context = env.engine.context
    local state = sentence_state(context, env)
    local live_raw = live_input(context)

    if input_caret(context) ~= #live_raw or
        not context:get_option("tiger_sentence_early_commit") or state.suspended then
        reset_early_evidence(state)
        save_transient_state(context, state, env)
        return
    end

    -- The first four raw encoding keys are never counted as stable evidence.
    local full_raw = state.committed_raw .. live_raw
    if #full_raw <= 4 or full_raw:match("^[Ss]+%d") or not full_raw:match("^[a-z;'0-9]+$") then
        reset_early_evidence(state)
        save_transient_state(context, state, env)
        return
    end
    ensure_lexicon(env)

    local generation = model_generation
    if correction.enabled then
        -- A corrected top or exhausted search cannot authorize early commit.
        -- Inspect this generation's ordinary result before building evidence
        -- that would immediately be discarded. The following evidence upgrade
        -- reuses its exact lattice and correction quota; it does not re-search.
        local current = decode(full_raw, false, state.committed_text, active_lock(state))
        if current.correction_incomplete or
            (current[1] and (current[1].correction_count or 0) > 0) then
            reset_early_evidence(state)
            state.empty_code_pending = nil
            save_transient_state(context, state, env)
            return
        end
        if generation ~= model_generation then
            synchronize_model_state(state)
            save_transient_state(context, state, env)
            return
        end
    end
    local decoded = decode(full_raw, true, state.committed_text, active_lock(state))
    if decoded.correction_incomplete or
        (decoded[1] and (decoded[1].correction_count or 0) > 0) then
        reset_early_evidence(state)
        state.empty_code_pending = nil
        save_transient_state(context, state, env)
        return
    end
    if generation ~= model_generation then
        synchronize_model_state(state)
        save_transient_state(context, state, env)
        return
    end
    local early_commit_evidence = decoded.early_commit_evidence or {}
    local truncated = early_commit_evidence.confidence_truncated or false
    -- Learning can affect which paths survive the Beam. If that same pool is
    -- truncated, even model-only BaseShare may be conditionally inflated.
    if decoded.learning_affected and truncated then
        reset_early_evidence(state)
        save_transient_state(context, state, env)
        return
    end
    -- The decode above ran synchronously for exactly this raw code, so the
    -- evidence generation always matches the live composition.
    local evidence_raw = full_raw
    -- Confidence intentionally excludes final-stage ranking priors. It can
    -- authorize a commit only when the committed text is still a prefix of
    -- the candidate displayed first after those priors rerank the menu. nil
    -- preserves merged incomplete-tail evidence with no display candidate.
    local visible_top = #decoded > 0 and decoded[1].text or nil

    if state.last_seen_raw == evidence_raw then
        try_commit_mature_prefix(env, state, evidence_raw, visible_top)
        return
    end

    local extends_previous_generation = state.last_seen_raw == "" or
        (#evidence_raw == #state.last_seen_raw + 1 and
         evidence_raw:sub(1, #state.last_seen_raw) == state.last_seen_raw)
    if not extends_previous_generation then
        state.trackers = {}
    end
    state.last_seen_raw = evidence_raw

    local prefixes = early_commit_evidence.prefixes or {}
    local merged_incomplete_tail = early_commit_evidence.merged_incomplete_tail or false
    local qualifying = {}
    for i = 1, #prefixes do
        local prefix = prefixes[i]
        local base_share = prefix.base_share or prefix.share or 0
        if prefix.text and prefix.text ~= "" and
            prefix.boundary_closed and
            prefix.share >= early_commit_minimum_share and
            (not truncated or base_share >= early_commit_strong_share) and
            prefix.raw_length > #state.committed_raw and
            #prefix.text > #state.committed_text and
            prefix.text:sub(1, #state.committed_text) == state.committed_text and
            auto_commit_matches_visible_top(visible_top, prefix.text) and
            (merged_incomplete_tail or prefix_belongs_to_visible(prefix, decoded)) then
            qualifying[prefix.text .. state_separator .. tostring(prefix.raw_length)] = prefix
        end
    end

    local retain_without_counting = next(qualifying) == nil and
        (early_commit_evidence.neutral_low_confidence or merged_incomplete_tail)
    if retain_without_counting then
        -- Comparison-only gap: keep supported trackers alive without letting
        -- them gain evidence, for at most three consecutive generations.
        state.trackers = retain_trackers_without_counting(
            state.trackers, prefixes, early_commit_evidence.neutral_low_confidence)
        save_transient_state(context, state, env)
        try_commit_mature_prefix(env, state, evidence_raw, visible_top)
        return
    end

    local next_trackers = {}
    for key, prefix in pairs(qualifying) do
        local tracker = state.trackers[key]
        if not tracker then
            tracker = {
                text = prefix.text,
                text_char_count = prefix.text_char_count or utf_length(prefix.text),
                raw_length = prefix.raw_length,
                evidence_count = 0,
                strong_count = 0,
                gap_count = 0,
                last_share = 0.0
            }
        end
        tracker.evidence_count = math.min(
            early_commit_required_evidence, tracker.evidence_count + 1)
        local base_share = prefix.base_share or prefix.share or 0
        tracker.strong_count = base_share >= early_commit_strong_share
            and math.min(early_commit_required_strong, tracker.strong_count + 1)
            or 0
        tracker.gap_count = 0
        tracker.last_share = prefix.share
        next_trackers[key] = tracker
    end
    state.trackers = next_trackers
    save_transient_state(context, state, env)
    try_commit_mature_prefix(env, state, evidence_raw, visible_top)
end

local function is_plain_char_key(key_event, repr)
    if key_event:ctrl() or key_event:alt() or key_event:super() then
        return nil
    end
    if #repr == 1 and repr:match("[a-z]") then
        return repr
    end
    if repr == "semicolon" then
        return ";"
    end
    if repr == "apostrophe" then
        return "'"
    end
    if repr:match("^[0-9]$") then
        return repr
    end
    local kp = repr:match("^KP_([0-9])$")
    if kp then
        return kp
    end
    return nil
end

-- 注：「s + 数字」的小数点判定内联在 processor 里，不在此处新增 local 函数 ——
-- 本文件主 chunk 的局部变量已到上限（200 个），见 AGENTS.md 铁律 #3。

-- Learning staging is processor-local. Only the immutable score index is
-- shared with the translator; pending confirmations never cross contexts.
local function learning_selection(env, state)
    local context = env.engine.context
    local live = live_input(context)
    local raw = state.committed_raw .. live
    if raw == "" then return nil, nil, raw end
    if live == "" and state.buffered_text ~= "" then
        return {text=state.committed_text, path={raw_length=#state.committed_raw}}, nil, raw
    end
    if raw:match("^[Ss]+%d") or not raw:match("^[a-z;'0-9]+$") then
        return nil, nil, raw
    end
    if context:get_property("_claw_feedback_ready") == "1" and live ~= "" and
        context:get_property("_tiger_native_raw") == live then
        return nil, nil, raw
    end
    ensure_lexicon(env)
    local composition = context.composition
    local segment = composition and not composition:empty() and composition:back()
    local target = segment and segment.selected_index or 0
    local results = decode(raw, false, state.committed_text, active_lock(state))
    local first, selected, visible = nil, nil, 0
    local seen = {}
    for _, item in ipairs(results) do
        if implicit_rank_allowed(item, raw, state.continuation_after_auto_commit) and
            item.text:sub(1, #state.committed_text) == state.committed_text and #item.text > #state.committed_text then
            first = first or item
            if visible == target then
                selected = item
                selected._learning_ahead = {}
                for i = 1, #seen do selected._learning_ahead[i] = seen[i] end
            end
            seen[#seen + 1] = item
            visible = visible + 1
        end
    end
    if not selected and live_input(context) == "" and state.buffered_text ~= "" then
        selected = {text=state.committed_text, path={raw_length=#state.committed_raw}}
    end
    return selected, first, raw
end

local function learning_stage(env, state, selected, raw, submitted_first)
    local live = env._tiger_learning
    if not live or live.mode == "" or not selected then return end
    if correction.affected(selected) then live.pending, live.baseline = {}, nil; return end

    local baseline = state.tab_pending and live.baseline or
        (not state.tab_pending and submitted_first)
    local first_choice = #(selected._learning_ahead or {}) == 0
    if first_choice then
        if features.first_choice_selection and state.first_choice_eligible and state.selection_explicit and state.tab_pending and
            baseline and not correction.affected(baseline) and
            (learning.candidate_is_direct(selected) or learning.candidate_is_composed_only(selected)) then
            local lock = active_lock(state)
            local floor = math.max(#state.committed_raw, lock and #lock.raw or 0)
            for _, e in ipairs(learning.first_choice_events(raw, selected, floor, live.mode)) do
                if #live.pending < 256 then live.pending[#live.pending + 1] = e end
            end
        end
        live.baseline = nil
        state.first_choice_eligible = false
        return
    end
    if baseline and not correction.affected(baseline) and
        learning.candidate_is_direct(baseline) and learning.candidate_is_direct(selected) then
        -- Pure Direct choices retain table rank. A visible cross-source rival
        -- can still compete when another Direct happens to head the menu.
        baseline = nil
        for _, ahead in ipairs(selected._learning_ahead or {}) do
            if correction.affected(ahead) or learning.candidate_is_composed_only(ahead) then
                if not baseline or (ahead.score or -math.huge) > (baseline.score or -math.huge) then baseline = ahead end
            end
        end
    end
    if baseline then
        local lock = active_lock(state)
        local floor = math.max(#state.committed_raw, lock and #lock.raw or 0)
        local events = learning.selection_events(raw, baseline, selected, floor, live.mode,
            live.store and live.store.index,
            function(text) return (supplement_matcher.known or {})[text] == true end)
        learning.plan_levels(live.store and live.store.index, events, raw, baseline, selected, correction.affected(baseline))
        for _, e in ipairs(events) do
            if #live.pending < 256 then
                local duplicate = false
                for _, old in ipairs(live.pending) do
                    if old.mode == e.mode and old.code == e.code and old.text == e.text and old.context == e.context and
                        old.raw_start == e.raw_start and old.raw_end == e.raw_end then duplicate = true; break end
                end
                if not duplicate then live.pending[#live.pending + 1] = e end
            end
        end
    end
    live.baseline = nil
end

learning_submit = function(env, selected, actual, expected)
    local live = env._tiger_learning
    if not live then return end
    if correction.affected(selected) then live.pending, live.baseline = {}, nil; return end
    local events, remaining = {}, {}
    if selected and actual ~= "" and actual == expected and live.mode ~= "" then
        for _, e in ipairs(live.pending) do
            if e.raw_end > selected.path.raw_length then remaining[#remaining + 1] = e
            elseif e.mode == live.mode and e.text_start >= #selected.text - #expected and
                selected.text:sub(e.text_start + 1, e.text_end) == e.text then events[#events + 1] = e end
        end
    end
    -- Consume before persistence: repeated notifications cannot reinforce it.
    live.pending, live.baseline = remaining, nil
    if learning.confirm(live.store, events) then reset_decode_cache() end
end

local function prepare_learning(env, attach)
    local schema, context = env.engine.schema, env.engine.context
    local enabled = true
    if schema and schema.config then
        local ok, value = pcall(function() return schema.config:get_bool("tiger_sentence/tab_learning") end)
        if ok and value == false then enabled = false end
    end
    local mode = enabled and ("整句|规则版本=" .. (lexicon_state.learning_rules or "") ..
        "|最优码限制=" .. tostring(lexicon_state.high_freq_limit) .. "|单字重码=" .. (active_allow_duplicate_single and "1" or "0")) or ""
    local schema_id = schema and schema.schema_id or "tiger_sentence"
    if env._tiger_learning_schema_id ~= schema_id then
        env._tiger_learning_schema_id = schema_id
        env._tiger_learning_name = "自学习-" .. schema_id:gsub('[%%/\\:%z%*%?"<>|%c]', function(c) return string.format("%%%02X", c:byte()) end)
    end
    local name = env._tiger_learning_name
    local live = env._tiger_learning
    if not live or live.mode ~= mode or live.name ~= name then
        if live and live.connection then live.connection:disconnect() end
        if live and live.update_connection then live.update_connection:disconnect() end
        if live and live.option_connection then live.option_connection:disconnect() end
        if live and live.buffer_commit_connection then live.buffer_commit_connection:disconnect() end
        live = {mode=mode, name=name, pending={}, hide_owned=live and live.hide_owned,
            store=enabled and learning.open(name) or nil}
        env._tiger_learning = live
        if attach and context.commit_notifier then
            -- Grouped slots run before Rime's ungrouped engine commit slot.
            -- Keep the menu suffix-only, then assemble ONE complete submission
            -- just before the host reads it (also covers taps and ASCII exits).
            live.buffer_commit_connection = context.commit_notifier:connect(function(ctx)
                local prefix = buffered_text(ctx)
                if prefix == "" then return end
                local candidate = ctx:get_selected_candidate()
                if candidate and candidate.type == "sentence_buffered" then
                    candidate.text = prefix .. candidate.text
                    candidate.type = "sentence_buffered_commit"
                end
            end, -100)
        end
        if attach and context.commit_notifier then
            live.connection = context.commit_notifier:connect(function(ctx)
                if live.mode == "" or not live.store or not live.store.db then return end
                -- The notifier confirms Rime submission, not application insertion.
                pcall(function()
                    local state = sentence_state(ctx, env)
                    local selected, first, raw = learning_selection(env, state)
                    if raw == "" or live.submitted_raw == raw then return end
                    live.submitted_raw = raw
                    -- Direct candidate taps have no preceding processor key.
                    -- Compare the submitted choice with this menu's first path.
                    learning_stage(env, state, selected, raw, first)
                    learning_submit(env, selected, ctx:get_commit_text(),
                        selected and state.buffered_text .. selected.text:sub(#state.committed_text + 1) or "")
                end)
            end)
        end
        if attach and context.update_notifier then
            live.update_connection = context.update_notifier:connect(function(ctx)
                if not ctx:is_composing() then
                    backspace.reset(ctx, env)
                    live.pending, live.baseline, live.submitted_raw = {}, nil, nil
                    if buffered_text(ctx) ~= "" then reset_sentence_state(ctx, env) end
                end
                local hide = buffered_text(ctx) ~= "" and live_input(ctx) == ""
                if hide or live.hide_owned then
                    live.hide_owned = hide
                    if ctx:get_option("_hide_candidate") ~= hide then
                        ctx:set_option("_hide_candidate", hide)
                    end
                end
            end)
        end
        if attach and context.option_update_notifier then
            live.option_connection = context.option_update_notifier:connect(function(ctx, name)
                if name == correction.option then
                    correction.sync(ctx)
                    local state = sentence_state(ctx, env)
                    reset_early_evidence(state)
                    state.empty_code_pending, state.tab_pending = nil, false
                    state.selection_explicit, state.first_choice_eligible = false, false
                    live.pending, live.baseline = {}, nil
                    save_transient_state(ctx, state, env)
                    if type(ctx.refresh_non_confirmed_composition) == "function" then
                        ctx:refresh_non_confirmed_composition()
                    end
                end
                if name == "ascii_mode" and ctx:get_option(name) and buffered_text(ctx) ~= "" then
                    ctx:confirm_current_selection()
                end
            end)
        end
    end
    if live.character_revision ~= characters.revision then
        live.character_revision = characters.revision
        live.pending, live.baseline, live.submitted_raw = {}, nil, nil
    end
    if not context:is_composing() then learning.refresh_scores(live.store) end
    local index = live.store and live.store.db and live.store.index or nil
    if live.active_index ~= index then
        live.active_index = index
        local state = sentence_state(context, env)
        reset_early_evidence(state)
        state.empty_code_pending = nil
        save_transient_state(context, state, env)
    end
    if learning_index ~= index or learning_mode ~= mode then
        learning_index, learning_mode = index, mode
        -- 学习结果会决定自造词要不要保留优先加权，改完再清解码缓存。
        if lexicon_state.refresh_supplement then lexicon_state.refresh_supplement() end
        reset_decode_cache()
    end
    return live
end

local function processor(key_event, env)
    if key_event:release() then
        if env._character_held ~= nil and env._character_held == key_event.keycode then env._character_held = nil; return 1 end
        return 2
    end
    backspace.observe(key_event, env.engine.context)
    if env._tiger_options then env._tiger_options.sync() end
    local ctx = env.engine.context
    local config = env.engine.schema and env.engine.schema.config
    local shortcut = config and type(config.get_string) == "function" and config:get_string("tiger_sentence/character_set_shortcut") or "Control+j"
    if config and not ctx:get_option("ascii_mode") and (type(config.get_bool) ~= "function" or config:get_bool("tiger_sentence/character_set_shortcut_enabled") ~= false) and
        key_event:repr() == shortcut then
        -- 部分前端（如 macOS 鼠须管）不向处理器转发按键松开事件，不能用 _character_held
        -- 拦截下一次按下，否则 Ctrl+J 切到全字集后无法再切回常用字集。
        env._character_held = key_event.keycode
        local full = ctx:get_option("tiger_sentence_characters_full")
        ctx:set_option(full and "tiger_sentence_characters_common" or "tiger_sentence_characters_full", true)
        return 1
    end
    env._character_held = nil
    characters.activate(ctx)
    if live_input(ctx) == "" and rime_api and rime_api.get_user_data_dir then
        characters.reload(rime_api.get_user_data_dir() .. "/tiger_sentence.common_characters.txt")
    end
    if env._character_revision ~= nil and env._character_revision ~= characters.revision then
        save_locks(ctx, {})
        env._tiger_sentence_transient = nil
        if env._tiger_learning then env._tiger_learning.pending, env._tiger_learning.baseline = {}, nil end
    end
    env._character_revision = characters.revision
    configure_memory(env)
    if ctx:get_option("tiger_native") and ctx:get_property("_claw_enabled") == "1" and not lexicon_state.built then
        lexicon_state.ensure_metadata(env)
    else
        ensure_lexicon(env)
    end
    local context = env.engine.context
    set_allow_duplicate_single(context)
    local learned = prepare_learning(env, true)
    learned.submitted_raw = nil
    local state = sentence_state(context, env)
    local repr = key_event:repr()
    -- 反斜杠全字集反查（前缀由 lua/yin_full.lua 放进输入串）：输入以 \ 开头时
    -- 整句处理器一律放行，交给 matcher / affix_segmentor@yin_full。
    if context:is_composing() and (context.input or ""):sub(1, 1) == "\\" then
        return 2
    end
    if state.buffered_text ~= "" and live_input(context) == "" and
        (repr == "Tab" or repr == "ISO_Left_Tab" or repr == "Shift+Tab" or
         repr == "Up" or repr == "Down" or repr == "Page_Up" or repr == "Page_Down") then
        return 1
    end
    if state.buffered_text ~= "" and type(context.caret_pos) == "number" and context.caret_pos < 1 then
        context.caret_pos = 1
    end
    if not context:is_composing() then learned.pending, learned.baseline = {}, nil end
    -- Mirror InputMethodEngine._dotAfterDigitArmed: the period following a
    -- digit output becomes an ASCII decimal point; any non-modifier key
    -- consumes the arm.
    local dot_armed = env._tiger_sentence_dot_armed or false
    if not is_modifier_repr(repr) then
        env._tiger_sentence_dot_armed = false
    end
    local ch = is_plain_char_key(key_event, repr)
    -- 「s + 数字」的小数点：period 键会先被 speller / punctuator 吃掉（speller
    -- 不接收这个键），必须由处理器直接送进输入串；speller.alphabet 里的 . 只负责
    -- 让 matcher 认可这段含点的编码。仅接在「s + 纯数字」之后，整段最多一个点，
    -- 其余点号仍交给 punctuator。
    if not ch and context:is_composing() and
        (repr == "period" or repr == "KP_Decimal") and
        not key_event:shift() and not key_event:ctrl() and
        not key_event:alt() and not key_event:super() then
        local composing_input = context.input or ""
        if composing_input:match("^[Ss]+%d+$") then
            ch = "."
        end
    end
    if ch then
        if not context:is_composing() and
            (state.committed_raw ~= "" or state.last_seen_raw ~= "" or
             next(state.trackers or {}) ~= nil or state.suspended or
             state.continuation_after_auto_commit or active_lock(state) or state.tab_pending) then
            reset_sentence_state(context, env)
            state = sentence_state(context, env)
        end
        -- Semicolon and apostrophe are rank selectors only for an existing
        -- composition. At idle, leave them to punctuator so symbols.yaml can
        -- commit Chinese punctuation directly.
        if not context:is_composing() and (ch == ";" or ch == "'") then
            return 2
        end
        set_allow_duplicate_single(context)
        if #live_input(context) >= max_raw_length then
            return 1
        end
        -- Digits are rank suffixes only while composing. Idle digits commit
        -- directly (half-width; full-width in full_shape mode). Returning
        -- them to Rime instead would push them into the speller alphabet
        -- and leave an unresolved composition behind.
        if ch:match("%d") and not context:is_composing() then
            if context:get_option("full_shape") then
                local full = { "０", "１", "２", "３", "４", "５", "６", "７", "８", "９" }
                env.engine:commit_text(full[tonumber(ch) + 1])
            else
                env.engine:commit_text(ch)
            end
            env._tiger_sentence_dot_armed = true
            return 1
        end
        local is_letter = ch:match("^[a-z]$") ~= nil
        local live_before = live_input(context)
        local caret = input_caret(context)
        local full_before = state.committed_raw .. live_before
        if caret ~= #live_before then
            learned.pending, learned.baseline = {}, nil
            invalidate_edit_state(context, state, env,
                #state.committed_raw + caret, #full_before + #ch)
            -- Keep Rime's real insertion/caret semantics. This edit is not
            -- evidence for either append-only auto-commit path or a Tab lock.
            context:push_input(ch)
            return 1
        end
        local confirm = state.tab_pending and is_letter
        if confirm and not features.first_choice_selection then
            local composition = context.composition
            local segment = composition and not composition:empty() and composition:back()
            confirm = segment and (segment.selected_index or 0) ~= 0
        end
        if confirm then
            ensure_lexicon(env)
            local composition = context.composition
            local segment = composition and not composition:empty() and composition:back()
            local target = segment and segment.selected_index or 0
            local decoded = decode(full_before, false, state.committed_text, active_lock(state))
            local selected, visible, seen = nil, 0, {}
            for _, item in ipairs(decoded) do
                if implicit_rank_allowed(item, full_before, state.continuation_after_auto_commit) and
                    item.text:sub(1, #state.committed_text) == state.committed_text and
                    #item.text > #state.committed_text then
                    if visible == target then
                        selected = item
                        selected._learning_ahead = {}
                        for i = 1, #seen do selected._learning_ahead[i] = seen[i] end
                        break
                    end
                    seen[#seen + 1] = item
                    visible = visible + 1
                end
            end
            if selected and selected.path and selected.path.raw_length > #state.committed_raw then
                learning_stage(env, state, selected, full_before)
                state.tab_pending = false
                state.selection_explicit, state.first_choice_eligible = false, false
                local boundaries, node = {}, selected.path
                while node and node.raw_length > 0 do
                    table.insert(boundaries, 1, tostring(node.raw_length) .. "," .. tostring(node.text_length) .. ";")
                    node = node.previous
                end
                state.locks[#state.locks + 1] = { raw = full_before:sub(1, selected.path.raw_length),
                    text = selected.text, boundaries = table.concat(boundaries) ..
                        (correction.affected(selected) and ("|" .. correction.corrected_raw(
                            full_before:sub(1, selected.path.raw_length), selected.path)) or "") }
                local commit
                if context:get_option("tiger_sentence_early_commit") then
                    commit = selected.text:sub(#state.committed_text + 1)
                    state.committed_text = selected.text
                    state.committed_raw = full_before:sub(1, selected.path.raw_length)
                end
                reset_early_evidence(state)
                state.empty_code_pending = nil
                state.suspended = false
                state.continuation_after_auto_commit = false
                save_sentence_state(context, state, env)
                if commit then
                    submit_early(env, state, selected, commit)
                end
                restore_composition_input(context, full_before:sub(#state.committed_raw + 1) .. ch)
                return 1
            end
        end
        state.tab_pending = false
        state.selection_explicit, state.first_choice_eligible = false, false
        learned.baseline = nil
        if not is_letter then
            state.empty_code_pending = nil
            save_transient_state(context, state, env)
        end
        context:push_input(ch)
        if is_letter then
            if not (full_before:match("^[Ss]+%d") or not (full_before .. ch):match("^[a-z;'0-9]+$")) then
                ensure_lexicon(env)
                if try_empty_code_commit(env, state, full_before, ch) then
                    return 1
                end
            end
        end
        try_early_commit(env)
        return 1
    end
    if not context:is_composing() then
        if dot_armed and (repr == "period" or repr == "KP_Decimal") and
            not key_event:shift() and not key_event:ctrl() and
            not key_event:alt() and not key_event:super() then
            env.engine:commit_text(".")
            return 1
        end
        return 2
    end
    local codepoint = key_event.keycode
    if context:has_menu() and type(codepoint) == "number" and
        codepoint >= 33 and codepoint <= 126 and
        string.char(codepoint):match("%p") and
        not key_event:ctrl() and not key_event:alt() and not key_event:super() then
        -- Letters and rank selectors were handled above. Submit while the
        -- sentence menu/raw input still identifies the corrected path. Once
        -- punctuator appends its segment, learning_selection cannot decode
        -- that input (e.g. zhhbi,) or recover the sentence's selected index.
        -- Keep punctuation handling in the configured Rime punctuator.
        local selected, _, raw = learning_selection(env, state)
        learning_stage(env, state, selected, raw)
        context:confirm_current_selection()
        return 2
    end
    if repr == "Return" or repr == "KP_Enter" then
        learned.pending, learned.baseline = {}, nil
        env.engine:commit_text(early_opencc_state.convert(context, state.buffered_text) .. live_input(context))
        context:clear()
        reset_sentence_state(context, env)
        return 1
    end
    if repr == "Escape" then
        learned.pending, learned.baseline = {}, nil
        context:clear()
        reset_sentence_state(context, env)
        return 1
    end
    if repr == "BackSpace" or repr == "Delete" then
        local remove_count = 1
        if repr == "BackSpace" then
            local raw, caret = live_input(context), input_caret(context)
            local span = 1
            if raw ~= "" and caret == #raw and backspace.unit(context) ~= "code" then
                -- Decode the current raw input before using the selected menu
                -- path. Selectors belong to the same final raw boundary.
                local selected = learning_selection(env, state)
                span = backspace.last_span(selected, #state.committed_raw + #raw, #state.committed_raw)
            end
            remove_count = backspace.count(context, env, raw, caret,
                state.committed_raw .. "\t" .. state.committed_text, span)
        end
        -- Conservatively discard staged corrections on manual edits; a new
        -- Tab correction can be recorded after the edit has been decoded.
        learned.pending, learned.baseline = {}, nil
        state.tab_pending = false
        state.selection_explicit, state.first_choice_eligible = false, false
        reset_early_evidence(state)
        state.empty_code_pending = nil
        if state.buffered_text ~= "" then
            local raw = live_input(context)
            local caret = input_caret(context)
            if repr == "BackSpace" and raw == "" then
                local letters = utf_chars(state.buffered_text)
                local removed = table.remove(letters)
                if not removed then
                    -- 缓冲已空却还走到这里：直接清掉，避免留下孤立的 "~"
                    reset_sentence_state(context, env)
                    context:clear()
                    return 1
                end
                state.buffered_text = table.concat(letters)
                if #state.committed_text < #removed then
                    state.committed_text = ""
                else
                    state.committed_text = state.committed_text:sub(1, #state.committed_text - #removed)
                end
                if state.buffered_text == "" then
                    reset_sentence_state(context, env)
                else
                    local lock = active_lock(state)
                    local corrected = lock and lock.boundaries:match("|([a-z;'0-9]+)$")
                    state.locks = {{raw=state.committed_raw, text=state.committed_text,
                        boundaries=tostring(#state.committed_raw)..","..tostring(#state.committed_text)..";" ..
                            (corrected and ("|" .. corrected) or "")}}
                    save_sentence_state(context, state, env)
                end
                reset_decode_cache()
                restore_composition_input(context, raw)
                return 1
            end
            local first = repr == "BackSpace" and caret - remove_count or caret
            if first < 0 or first >= #raw then return 1 end
            local remaining = raw:sub(1, first) .. raw:sub(first + remove_count + 1)
            invalidate_edit_state(context, state, env,
                #state.committed_raw + first, #state.committed_raw + #remaining,
                remove_count == 1 and first == #raw - 1 and raw:sub(-1) or nil)
            restore_composition_input(context, remaining)
            if type(context.caret_pos) == "number" then context.caret_pos = first + 1 end
            return 1
        end
        if active_lock(state) or (repr == "BackSpace" and remove_count > 1) then
            local raw = live_input(context)
            local caret = input_caret(context)
            local first = repr == "BackSpace" and caret - remove_count or caret
            if first < 0 or first >= #raw then
                save_transient_state(context, state, env)
                return 2
            end
            local remaining = raw:sub(1, first) .. raw:sub(first + remove_count + 1)
            invalidate_edit_state(context, state, env,
                #state.committed_raw + first, #state.committed_raw + #remaining,
                remove_count == 1 and first == #raw - 1 and raw:sub(-1) or nil)
            if remaining == "" then
                context:clear()
                reset_sentence_state(context, env)
            else
                local edit = repr == "BackSpace" and context.pop_input or context.delete_input
                if type(edit) == "function" then
                    edit(context, remove_count)
                else
                    restore_composition_input(context, remaining)
                    if type(context.caret_pos) == "number" then context.caret_pos = first end
                end
            end
            return 1
        end
        save_transient_state(context, state, env)
        return 2
    end
    if repr == "Left" or repr == "Right" or repr == "Home" or repr == "End" then
        learned.pending, learned.baseline = {}, nil
        -- Let navigator move the caret; old append evidence and a pending Tab
        -- confirmation do not survive manual cursor navigation.
        state.tab_pending = false
        state.selection_explicit, state.first_choice_eligible = false, false
        reset_early_evidence(state)
        state.empty_code_pending = nil
        save_transient_state(context, state, env)
        if state.buffered_text ~= "" and (repr == "Home" or (repr == "Left" and input_caret(context) == 0)) then
            context.caret_pos = 1
            return 1
        end
        return 2
    end
    if repr == "Tab" or repr == "ISO_Left_Tab" or repr == "Shift+Tab" then
        if not state.tab_pending and learned.store and learned.store.db then
            local _, first = learning_selection(env, state)
            learned.baseline = first
        end
        reset_early_evidence(state)
        state.suspended = true
        state.empty_code_pending = nil
        save_transient_state(context, state, env)
        if cycle_candidate_highlight(context, repr == "Tab" and 1 or -1, state.selection_explicit) then
            state.tab_pending = true
            state.selection_explicit = true
            state.first_choice_eligible = features.first_choice_selection and context.composition:back().selected_index == 0
            save_transient_state(context, state, env)
            return 1
        end
        -- Without a usable menu, leave the key to the schema's Down/Up
        -- bindings and the standard navigator.
        return 2
    end
    if repr == "Up" or repr == "Down" or repr == "Page_Up" or repr == "Page_Down" then
        state.selection_explicit = true
        state.first_choice_eligible = false
        reset_early_evidence(state)
        state.suspended = true
        state.empty_code_pending = nil
        save_transient_state(context, state, env)
        return 2
    end
    if repr == "space" then
        if context:has_menu() then
            local selected, _, raw = learning_selection(env, state)
            learning_stage(env, state, selected, raw)
            context:confirm_current_selection()
        end
        learned.pending, learned.baseline = {}, nil
        reset_sentence_state(context, env)
        return 1
    end
    return 2
end

local M = {}

-- 供原生 Claw 引擎拉取个人词库（自造词/降权词）与自学习快照。
-- 仅在未装入/变更时按需调用，不增加主 chunk 局部变量。
function M.claw_snapshot(env, version)
    local ctx = env.engine.context
    characters.activate(ctx)
    lexicon_state.ensure_metadata(env)
    set_allow_duplicate_single(ctx)
    local live = prepare_learning(env)
    if live.store and not live.store.db then return false end
    local index = live.store and live.store.index
    if env._claw_index == index and env._claw_version == version and
       env._claw_mode == live.mode and ctx:get_property("_claw_revision") ~= "" then
        return true
    end
    local rows = {live.mode, tostring(supplement.user_word_reward)}
    local function row(...)
        local fields = {...}
        for _, v in ipairs(fields) do
            assert(not tostring(v):find("[%z\t\r\n]"))
        end
        rows[#rows + 1] = table.concat(fields, "\t") .. "\t"
    end
    for _, entry in ipairs(zaoci_bridge.entries() or {}) do
        row(supplement.demoted(entry.code, entry.word) and "D" or "W", entry.code, entry.word)
    end
    for _, e in ipairs(live.store and live.store.events or {}) do
        if e.mode == live.mode then row(e.levels, e.code, e.text, e.context or "") end
    end
    ctx:set_property("_claw_data", table.concat(rows, "\n"))
    ctx:set_property("_claw_revision", tostring((tonumber(ctx:get_property("_claw_revision")) or 0) + 1))
    env._claw_index, env._claw_version, env._claw_mode = index, version, live.mode
    return true
end

-- 纠错候选的注释符号（默认 ✨）。可在方案里用 tiger_sentence/correction_mark
-- 覆盖，例如把 custom.yaml 写成：
--   patch:
--     "tiger_sentence/correction_mark": "✓"
-- 只读一次并缓存；改动后重新部署/重启前端生效。
-- 主 chunk 的局部变量已达 200 上限（上游新增模块后更紧），纠错注释符号
-- 的状态放到全局表里，不再占用 local。
correction_mark_state = { default = "✨", cached = nil }

function correction_mark_state.get(env)
    if correction_mark_state.cached then
        return correction_mark_state.cached
    end
    local mark
    local schema = env and env.engine and env.engine.schema
    if schema and schema.config then
        local ok, value = pcall(function()
            return schema.config:get_string("tiger_sentence/correction_mark")
        end)
        if ok and type(value) == "string" and value ~= "" then
            mark = value
        end
    end
    correction_mark_state.cached = mark or correction_mark_state.default
    return correction_mark_state.cached
end

local function translator(input, seg, env)
    local context = env.engine.context
    -- 原生引擎已接管本次虎码翻译（含普通虎码 _tiger_native_raw 与 s+数字 _tiger_native_sentence_done），
    -- 避免在候选不足一页或按键委托瞬间触发 ensure_lexicon 把 9 MB Lua 码表载入堆内存。
    if context:get_property("_tiger_native_raw") == input or
        context:get_property("_tiger_native_sentence_done") == input then
        return
    end
    -- 混输已经由 dispatch 解码，避免为含反引号的串重复装入虎码词库。
    if tiger_native_query and input:find("`", 1, true) and
        context:get_option("tiger_native") then return end
    -- 删词输入（编码 + ``/``）由 tiger_zaoci 负责，整句不参与，
    -- 否则整句候选会混进删词列表（那些候选删不掉）。
    if input:match("^[a-z]+/$") then return end
    -- 拼音反查 / 造词 / 快符 / 符号 / 时间日期 / 计算器这些分段各有自己的
    -- 翻译器。它们把前缀剥掉后，分段内容是纯字母串（'nihao → nihao、
    -- `uawh → uawh），整句若照常解码就会当成虎码，混进虎码候选
    -- （'nihao 多出「玉𡦀」、`uawh 多出「打怎」）。
    if seg:has_tag("yin_add_user") or seg:has_tag("yin_flypy") or
        seg:has_tag("yin_qp") or seg:has_tag("yin_zrm") or
        seg:has_tag("yin_mspy") or seg:has_tag("yin_sogou") or
        seg:has_tag("zaoci") or seg:has_tag("yin_full") or seg:has_tag("kf") or
        -- 回删到只剩暂存前缀时，内部标记 "~" 同时带有 abc 和 punct 标签。
        (seg:has_tag("punct") and not (input == "~" and seg.start == 0 and
            buffered_text(context) ~= "")) or seg:has_tag("shijian2") or
        seg:has_tag("expression") then
        return
    end
    -- 含小数点或非虎码字符（如 s3.14 / s0.5 / //1 / =1+2）不可能产生虎码候选，
    -- 在 ensure_lexicon 之前短路，避免无谓加载 Lua 词库。
    if not input:match("^[a-z;'0-9]+$") and
        not (input:sub(1, 1) == "~" and seg.start == 0 and buffered_text(context) ~= "") then
        return
    end
    configure_memory(env)
    ensure_lexicon(env)
    local state = sentence_state(context, env)
    set_allow_duplicate_single(context)
    prepare_learning(env)
    local committed_text = state.committed_text
    local committed_raw = state.committed_raw
    local buffered = state.buffered_text
    if buffered ~= "" then
        -- Never translate the full context into a later punctuation segment.
        if seg.start ~= 0 or input:sub(1, 1) ~= "~" then return end
        input = input:sub(2)
    end
    -- With no live code, the only visible value is the editable buffer.
    -- Replaying its entire locked history just to yield an empty suffix made
    -- repeated text-only Backspace unnecessarily expensive. Do not bypass
    -- decoding for an inconsistent/foreign lock or a nonempty suffix.
    local lock = active_lock(state)
    if buffered ~= "" and input == "" and lock and
        lock.raw == committed_raw and lock.text == committed_text then
        local cand = Candidate("sentence_buffered", seg.start, seg._end, "", "")
        cand.quality = 1000
        cand.preedit = buffered
        yield(cand)
        return
    end
    local raw = committed_raw .. input
    local results = decode(raw, false, committed_text, lock)
    local yielded = 0
    for i = 1, #results do
        local item = results[i]
        if implicit_rank_allowed(
                item, raw, state.continuation_after_auto_commit) and
            (committed_text == "" or
             item.text:sub(1, #committed_text) == committed_text) then
            local text = committed_text == "" and item.text or item.text:sub(#committed_text + 1)
            local preedit = item.segmented
            if committed_raw ~= "" then
                -- Same-generation menu refreshes (including text-only
                -- Backspace) reuse the suffix but prepend the current buffer.
                if item._display_floor ~= #committed_raw then
                    item._display_floor = #committed_raw
                    item._display_suffix = trim_segmented_after_raw_prefix(preedit, #committed_raw)
                end
                preedit = item._display_suffix
            end
            if text ~= "" or buffered ~= "" then
                local cand = Candidate(buffered ~= "" and "sentence_buffered" or "sentence",
                    seg.start, seg._end, text,
                    (item.correction_count or 0) > 0 and correction_mark_state.get(env) or "")
                if buffered ~= "" then cand.quality = 1000 end
                if zaoci_bridge.is_user_word(item.text) then cand.comment = "〔自造词〕" end
                cand.preedit = buffered .. (buffered ~= "" and preedit ~= "" and " " or "") .. preedit
                yield(cand)
                yielded = yielded + 1
                if yielded >= candidate_limit then return end
            end
        end
    end
    if yielded == 0 and buffered ~= "" then
        local cand = Candidate("sentence_buffered", seg.start, seg._end, input, "")
        cand.quality = 1000
        cand.preedit = buffered .. (input ~= "" and " " or "") .. input
        yield(cand)
    end
end

M.correction = correction
M.decode = decode
M.decode_full = decode_full
M.ensure_lexicon = ensure_lexicon
M.data_status = data_status
M.apply_high_freq_limit = function(limit)
    if limit == nil then return end
    local value = math.floor(tonumber(limit) or 0)
    if value < 0 then
        value = 0
    end
    rebuild_lexicon(value)
end
M.reset_decode_cache = reset_decode_cache
M.results_equal = results_equal
M.model_status = model_status
M.load_ngram_model = kn_reader.load
M.supplement_status = function()
    return {
        path = supplement_matcher.path,
        count = supplement_matcher.count or 0,
        error = supplement_matcher.error
    }
end
M.lexical_status = function()
    return {
        loaded = ranking_prior.lexical_model ~= nil,
        path = ranking_prior.lexical_model and ranking_prior.lexical_model.path or nil,
        error = ranking_prior.lexical_load_error,
        entries = ranking_prior.lexical_model and ranking_prior.lexical_model.entry_count or 0,
        bytes = ranking_prior.lexical_model and ranking_prior.lexical_model.bytes or 0,
        minimum_length = ranking_prior.lexical_model and
            ranking_prior.lexical_model.minimum_length or nil,
        maximum_length = ranking_prior.lexical_model and
            ranking_prior.lexical_model.maximum_length or nil
    }
end
M.find_raw_length_for_text = find_raw_length_for_text
M.lexicon_probe = function(code)
    local candidates = lexicon_state.codes[code]
    if not candidates then
        return nil
    end
    local copy = {}
    for index = 1, #candidates do
        copy[index] = {
            t = candidates[index].t,
            r = candidates[index].r,
            optimal_single = candidates[index].optimal_single or false,
            whole_single_reward_eligible = candidates[index].whole_single_reward_eligible or false,
            primary_single = candidates[index].primary_single or false
        }
    end
    return copy
end
-- Read-only view for benchmarks and diagnostics; callers must not mutate.
M.lexicon_lengths = function()
    local copy = {}
    for index = 1, #lexicon_state.lengths do
        copy[index] = lexicon_state.lengths[index]
    end
    return copy
end
M.lexicon_data_view = function()
    ensure_lexicon(nil)
    return {
        codes = lexicon_state.codes,
        lengths = lexicon_state.lengths
    }
end
M.capture_empty_code_candidate = capture_empty_code_candidate
-- Independent full-text oracle for regression tests of lazy path scoring.
M.reference_isolation_penalty = isolation_penalty
M.reference_path_isolation_penalty = ranking_prior.reference_path_isolation_penalty
M.path_isolation_penalty = path_isolation_penalty
M.has_complete_candidate = has_complete_candidate
M.apply_auto_select_min_code_length = lexicon_state.apply_auto_select_min_code_length
M.build_prefix_evidence = build_prefix_evidence
M.find_prefix_evidence = find_prefix_evidence
M.common_text_prefix = common_text_prefix
M.strong_empty_code_candidate = strong_empty_code_candidate
M.prefix_extends = prefix_extends
M.set_model_enabled = function(enabled)
    local disabled = enabled == false
    if disabled == model_disabled then
        return
    end
    model_disabled = disabled
    close_model()
    model_generation = model_generation + 1
    kn_model = false
    kn_load_error = nil
    clear_model_dependent_caches()
end
M.prefix_contradicted = prefix_contradicted
M.retain_trackers_without_counting = retain_trackers_without_counting
M.auto_commit_matches_visible_top = auto_commit_matches_visible_top
M.competing_boundary_end = competing_boundary_end
M.performance_status = function()
    return {
        current = {
            decode_calls = performance.decode_calls,
            decode_total_ms = performance.decode_total_ms,
            decode_max_ms = performance.decode_max_ms,
            page_misses = performance.page_misses,
            page_bytes = performance.page_bytes,
            early_evidence_builds = performance.early_evidence_builds,
            isolation_hits = performance.isolation_hits,
            isolation_misses = performance.isolation_misses
        },
        last = performance.last
    }
end
-- Does not load the model, advance a learning epoch, or force a collection.
M.memory_status = function()
    return {profile=active_memory_profile, lua_kib=collectgarbage("count"),
        logp_entries=#logp_cache_keys, logp_limit=logp_cache_limit,
        observed_entries=#observed_cache_keys, observed_limit=observed_cache_limit,
        isolation_entries=#isolation_cache_keys, isolation_limit=ISOLATION_CACHE_ENTRIES,
        lexical_bytes=ranking_prior.lexical_model and ranking_prior.lexical_model.bytes or 0,
        model=kn_model and kn_model.cache_status and kn_model.cache_status() or nil}
end
M.set_memory_profile = set_memory_profile
M.configure_memory = configure_memory
-- Offline evaluation hook.  Production entry points keep the compiled
-- defaults; the benchmark tool can vary one parameter at a time without
-- source rewriting.  Resetting both lookup and lattice caches is required
-- because isolation values and path ordering are parameter-dependent.
M.set_decoder_parameters_for_test = function(values)
    values = values or {}
    local function bounded(name, current, minimum, maximum, integer)
        local value = values[name]
        if value == nil then return current end
        value = tonumber(value)
        if not value or value ~= value or math.abs(value) == math.huge or
            value < minimum or value > maximum then
            error(string.format("invalid decoder parameter %s", name))
        end
        return integer and math.floor(value) or value
    end
    beam_width = bounded("beam_width", beam_width, 1, 5000, true)
    long_input_full_beam_length = bounded(
        "long_input_full_beam_length", long_input_full_beam_length, 0, max_raw_length, true)
    long_input_beam_width = bounded(
        "long_input_beam_width", long_input_beam_width, 1, 5000, true)
    rank_penalty = bounded("rank_penalty", rank_penalty, 0, 10, false)
    emitted_character_reward = bounded(
        "emitted_character_reward", emitted_character_reward, -10, 10, false)
    whole_input_single_character_reward = bounded(
        "whole_input_single_character_reward", whole_input_single_character_reward, 0, 20, false)
    ranking_prior.canonical_code_reward = bounded(
        "canonical_code_reward", ranking_prior.canonical_code_reward, 0, 10, false)
    ranking_prior.lexical_prior_weight = bounded(
        "lexical_prior_weight", ranking_prior.lexical_prior_weight, 0, 10, false)
    isolation_threshold = bounded(
        "isolation_threshold", isolation_threshold, 0, 1000000, true)
    isolation_lambda = bounded("isolation_lambda", isolation_lambda, 0, 20, false)
    ranking_prior.canonical_isolation_factor = bounded(
        "canonical_isolation_factor", ranking_prior.canonical_isolation_factor, 0, 1, false)
    ranking_prior.canonical_isolation_min_code_length = bounded(
        "canonical_isolation_min_code_length",
        ranking_prior.canonical_isolation_min_code_length, 2, 16, true)
    clear_lookup_caches()
    reset_decode_cache()
end
M.decoder_parameters = function()
    return {
        beam_width = beam_width,
        long_input_full_beam_length = long_input_full_beam_length,
        long_input_beam_width = long_input_beam_width,
        rank_penalty = rank_penalty,
        emitted_character_reward = emitted_character_reward,
        whole_input_single_character_reward = whole_input_single_character_reward,
        canonical_code_reward = ranking_prior.canonical_code_reward,
        lexical_prior_weight = ranking_prior.lexical_prior_weight,
        isolation_threshold = isolation_threshold,
        isolation_lambda = isolation_lambda,
        canonical_isolation_factor = ranking_prior.canonical_isolation_factor,
        canonical_isolation_min_code_length = ranking_prior.canonical_isolation_min_code_length
    }
end
-- 拼音反查引擎（lua/tiger_sentence_pinyin.lua）在本文件第二实例上换用
-- pinyin.qp.codes.txt 时设置；清除词库与解码缓存后于下次解码重建。
M.set_data_file_override = function(map)
    data_file_override = (map and next(map)) and map or nil
    lexicon_state.built = false -- 强制 ensure_lexicon 按新映射重建
    clear_model_dependent_caches()
end
-- 原型：切换为分页拼音码表索引（handle 来自 lua/tiger_sentence_pinyin_index.lua）。
M.set_codes_index_override = function(handle)
    if not handle then return end
    data_file_override = data_file_override or {}
    data_file_override.__pinyin_index__ = handle
    lexicon_state.built = false
    clear_model_dependent_caches()
end
-- 反查多候选：允许码表里的全部同音单字参与组句（与 auto_select_min_code_length 解耦）。
-- 只应由拼音反查实例在「音节标记 + 短输入」时打开；虎码主路径保持原行为。
M.set_allow_duplicate_single = function(enabled)
    local value = not not enabled
    if active_allow_duplicate_single ~= value then
        active_allow_duplicate_single = value
        lexicon_state.auto_selection_generation = lexicon_state.auto_selection_generation + 1
        if reset_decode_cache then reset_decode_cache() end
    end
end
-- 反查简拼边开关：全拼允许、双拼关闭（见 lexicon_state.allow_abbreviation_edges）。
M.set_allow_abbreviation_edges = function(enabled)
    local value = not not enabled
    if lexicon_state.allow_abbreviation_edges ~= value then
        lexicon_state.allow_abbreviation_edges = value
        if reset_decode_cache then reset_decode_cache() end
    end
end
-- 双拼严格模式：整段简拼（jsj=计算机、nh=你好）也过滤掉；全拼不启用。
M.set_strict_abbreviation = function(enabled)
    local value = not not enabled
    if lexicon_state.strict_abbreviation ~= value then
        lexicon_state.strict_abbreviation = value
        if reset_decode_cache then reset_decode_cache() end
    end
end
-- 混输原型：临时把外挂词条并入当前码表解码，结束后还原（不污染虎码词库）。
M.decode_with_overlay = function(raw, overlay, reset, short_positions)
    ensure_lexicon(nil)
    if not overlay or not next(overlay) then
        return decode(raw, false, "", nil)
    end
    local saved_allow_positions = lexicon_state.allow_short_positions
    local saved_allow_key = lexicon_state.allow_short_key
    lexicon_state.allow_short_positions, lexicon_state.allow_short_key = short_positions, ""
    if short_positions then
        local parts = {}
        for position in pairs(short_positions) do
            parts[#parts + 1] = tostring(position)
        end
        table.sort(parts)
        lexicon_state.allow_short_key = table.concat(parts, ",")
    end
    local saved_codes, saved_lengths = {}, lexicon_state.lengths
    local lengths, have = {}, {}
    for _, value in ipairs(saved_lengths) do
        lengths[#lengths + 1] = value
        have[value] = true
    end
    for code, entries in pairs(overlay) do
        local previous = lexicon_state.codes[code]
        saved_codes[code] = previous == nil and false or previous
        lexicon_state.codes[code] = entries
        local code_length = #code
        if not have[code_length] then
            lengths[#lengths + 1] = code_length
            table.sort(lengths)
            have[code_length] = true
        end
    end
    lexicon_state.lengths = lengths
    if reset ~= false then reset_decode_cache() end
    local ok, result = pcall(decode, raw, false, "", nil)
    for code in pairs(overlay) do
        local previous = saved_codes[code]
        lexicon_state.codes[code] = previous == false and nil or previous
    end
    lexicon_state.lengths = saved_lengths
    if reset ~= false then reset_decode_cache() end
    lexicon_state.allow_short_positions, lexicon_state.allow_short_key = saved_allow_positions, saved_allow_key
    if not ok then return {} end
    return result
end
-- 语义化别名：拼音实例初始化时设置与形码不同的 beam 参数。
M.configure_decoder_parameters = M.set_decoder_parameters_for_test
-- Host opt-in hook; call between key events on the owning Lua thread. Do not
-- close the model or drop active Beam/locks/evidence/learning transactions.
-- A full collection is deliberately explicit, never performed on every key.
M.trim_memory = function()
    clear_lookup_caches()
    if kn_model and kn_model.trim_caches then kn_model.trim_caches() end
    learning.trim_caches(learning_index)
    collectgarbage("collect")
    return M.memory_status()
end
M.processor = processor
M.translator = translator
M.buffer_filter = function(input, env)
    local buffered = buffered_text(env.engine.context) ~= ""
    for candidate in input:iter() do
        if not buffered or candidate.type == "sentence_buffered" then yield(candidate) end
    end
end
M.apply_source_ordering_for_test = learning.apply_source_ordering
M.dedup_limit_for_test = dedup_limit
M.learning = learning
M.set_learning_for_test = function(index, mode)
    learning_index, learning_mode = index, mode or ""
    reset_decode_cache()
end
M.processor_component = {
    init = function(env)
        configure_memory(env); M.options.init(env)
    end,
    func = processor,
    fini = function(env)
        backspace.reset(env.engine.context, env)
        M.options.fini(env)
        local live = env._tiger_learning
        if live and live.connection then live.connection:disconnect() end
        if live and live.update_connection then live.update_connection:disconnect() end
        if live and live.option_connection then live.option_connection:disconnect() end
        if live and live.buffer_commit_connection then live.buffer_commit_connection:disconnect() end
        if live and live.hide_owned then env.engine.context:set_option("_hide_candidate", false) end
        -- A schema change cancels text still owned by this composition.
        if buffered_text(env.engine.context) ~= "" then
            env.engine.context:clear()
            reset_sentence_state(env.engine.context, env)
        end
        env._tiger_learning = nil
    end
}
-- These are user preferences, not per-application composition state. Keep a
-- separate small Rime Config so API/mobile toggles persist too (switcher's
-- save_options only saves switcher commands). Never rewrite user.yaml or the
-- user's default.custom.yaml. Disk I/O occurs on load/toggle, never each key.
M.options = {};
(function()
    local defaults = {
        tiger_sentence_early_commit = true,
        tiger_sentence_early_commit_to_preedit = false,
        tiger_sentence_key_correction = false,
        -- 辅助开关：librime 的 reset 会在每个新会话把它们写回默认，所以这里统一
        -- 持久化到 tiger_sentence.options.yaml，并在 init/按键前重放（见 open_store）。
        pinyin = false,
        chaifen = false,
        emoji_cn = false,
        charset_comment_filter = false,
        udpf_switch = false,
        yin = true,
        pinyin_no_model = false,
        repeat_z = false,
        -- 原生五阶引擎（可选加速）：只在用户目录装了 libtiger-native.dylib
        -- 时才会启用。默认开；缺插件时无害，组件不存在即自动回退到 Lua。
        tiger_native = true
    }
    -- radio 组按「选中档的 option 名」保存；首次默认见 default 字段。
    local groups = {
        { path = "options/tiger_sentence_hans",
          options = { "s2s", "s2t", "s2hk", "s2tw" }, default = "s2s" },
        { path = "options/tiger_sentence_yin_scheme",
          options = { "yin_flypy", "yin_qp", "yin_zrm", "yin_mspy", "yin_sogou" }, default = "yin_flypy" }
    }
    local group_of = {}
    for _, group in ipairs(groups) do
        group.members = {}
        for _, name in ipairs(group.options) do
            group.members[name] = true
            group_of[name] = group
        end
    end
    local stores = {}
    local level_path = "options/tiger_sentence_correction_level"
    local function valid_level(level)
        return level == "off" or correction.level_penalties[level] ~= nil
    end
    local function read_string(config, key)
        if type(config.get_string) == "function" then return config:get_string(key) end
    end
    local function open_store()
        if type(Config) ~= "function" or not rime_api or
            type(rime_api.get_user_data_dir) ~= "function" then return nil end
        local directory = rime_api.get_user_data_dir()
        if not directory or directory == "" then return nil end
        local path = directory .. "/tiger_sentence.options.yaml"
        if stores[path] then return stores[path] end
        local config = Config()
        if file_exists(path) then config:load_from_file(path) end
        local legacy = Config()
        if file_exists(directory .. "/user.yaml") then legacy:load_from_file(directory .. "/user.yaml") end
        local store = {config=config, path=path, values={}, revision=0}
        for name in pairs(defaults) do
            local value = config:get_bool("options/" .. name)
            if value == nil then value = legacy:get_bool("var/option/" .. name) end
            store.values[name] = value
        end
        local level = read_string(config, level_path)
        if not valid_level(level) then
            local count = 0
            for option, choice in pairs(correction.level_options) do
                if legacy:get_bool("var/option/" .. option) then level=choice; count=count+1 end
            end
            if count ~= 1 then level=nil end
        end
        if not valid_level(level) then
            local old = store.values[correction.option]
            level = old ~= nil and (old and "medium" or "off") or nil
        end
        store.level = level
        if level then store.values[correction.option] = level ~= "off" end
        local unit = read_string(config, backspace.path)
        store.backspace_unit = backspace.valid(unit) and unit or nil
        local repertoire = read_string(config, characters.path)
        store.character_set = characters.valid(repertoire) and repertoire or nil
        store.groups = {}
        for _, group in ipairs(groups) do
            local value = read_string(config, group.path)
            if not group.members[value] then
                value = nil
                for _, name in ipairs(group.options) do
                    if legacy:get_bool("var/option/" .. name) then value = name end
                end
            end
            store.groups[group.path] = value or group.default
        end
        stores[path] = store
        return store
    end
    local function apply_level(context, level)
        -- Set the selected member first. Rime may synchronously translate
        -- between notifications, so keep an enabled state throughout changes.
        local selected = correction.option_for_level(level)
        if not context:get_option(selected) then context:set_option(selected, true) end
        for option in pairs(correction.level_options) do
            if option ~= selected and context:get_option(option) then context:set_option(option, false) end
        end
        local enabled = level ~= "off"
        if context:get_option(correction.option) ~= enabled then context:set_option(correction.option, enabled) end
        correction.set_level(level)
        set_property_if_changed(context, "tiger_sentence_correction_level", level)
    end
    -- Radio groups: enable the selected member first, then clear the others,
    -- so a synchronous re-translation never sees an empty group.
    local function apply_group(context, group, selected)
        if group.members[selected] and not context:get_option(selected) then
            context:set_option(selected, true)
        end
        for _, name in ipairs(group.options) do
            if name ~= selected and context:get_option(name) then context:set_option(name, false) end
        end
    end
    local function save_store(store, context)
        local saved, accepted = pcall(function()
            for option, choice in pairs(store.values) do store.config:set_bool("options/" .. option, choice) end
            if store.level then store.config:set_string(level_path, store.level) end
            if store.backspace_unit then store.config:set_string(backspace.path, store.backspace_unit) end
            if store.character_set then store.config:set_string(characters.path, store.character_set) end
            for _, group in ipairs(groups) do
                store.config:set_string(group.path, store.groups[group.path])
            end
            return store.config:save_to_file(store.path)
        end)
        set_property_if_changed(context, "tiger_sentence_options_error",
            saved and accepted and "" or "Unable to save tiger_sentence.options.yaml")
        return saved and accepted
    end
    function M.options.sync(env)
        local live = env._tiger_options
        if not live or live.syncing or live.revision == live.store.revision then return end
        live.syncing = true
        local context = env.engine.context
        for name, fallback in pairs(live.defaults) do
            if name ~= correction.option then
                local value = live.store.values[name]
                if value == nil then value = fallback end
                if context:get_option(name) ~= value then context:set_option(name, value) end
            end
        end
        apply_level(context, live.store.level or live.default_level)
        backspace.apply(context, live.store.backspace_unit or live.default_backspace_unit)
        local previous = context:get_option("tiger_sentence_characters_full") and "full" or "common"
        local repertoire = live.store.character_set or live.default_characters
        characters.apply(context, repertoire)
        if previous ~= repertoire then
            save_locks(context, {})
            env._tiger_sentence_transient = nil
            if env._tiger_learning then env._tiger_learning.pending, env._tiger_learning.baseline = {}, nil end
        end
        characters.activate(context)
        for _, group in ipairs(groups) do
            apply_group(context, group, live.store.groups[group.path] or group.default)
        end
        live.revision = live.store.revision
        live.syncing = false
    end
    function M.options.init(env)
        local ok, store = pcall(open_store)
        if not ok or not store then return end
        characters.reload(rime_api.get_user_data_dir() .. "/tiger_sentence.common_characters.txt")
        local context = env.engine.context
        local live = {store=store, defaults={}, revision=-1}
        live.sync = function() M.options.sync(env) end
        env._tiger_options = live
        for name, fallback in pairs(defaults) do
            local value = env.engine.schema.config:get_bool("tiger_sentence/option_defaults/" .. name)
            if value == nil then value = fallback end
            live.defaults[name] = value
        end
        local level = read_string(env.engine.schema.config, "tiger_sentence/option_defaults/tiger_sentence_correction_level")
        live.default_level = valid_level(level) and level or (live.defaults[correction.option] and "medium" or "off")
        local unit = read_string(env.engine.schema.config, "tiger_sentence/option_defaults/tiger_sentence_backspace_unit")
        live.default_backspace_unit = backspace.valid(unit) and unit or "character"
        local repertoire = read_string(env.engine.schema.config, "tiger_sentence/option_defaults/tiger_sentence_character_set")
        live.default_characters = characters.valid(repertoire) and repertoire or "common"
        M.options.sync(env)
        live.connection = context.option_update_notifier:connect(function(ctx, name)
            if live.syncing then return end
            local repertoire = characters.options[name]
            if repertoire then
                if not ctx:get_option(name) then return end
                local previous = store.character_set or live.default_characters
                live.syncing = true
                characters.apply(ctx, repertoire)
                live.syncing = false
                store.character_set = repertoire
                store.revision = store.revision + 1
                if not save_store(store, ctx) then
                    store.character_set = previous
                    store.config:set_string(characters.path, previous)
                    live.syncing = true
                    characters.apply(ctx, previous)
                    live.syncing = false
                    return
                end
                characters.reload(rime_api.get_user_data_dir() .. "/tiger_sentence.common_characters.txt")
                characters.activate(ctx)
                save_locks(ctx, {})
                env._tiger_sentence_transient = nil
                if env._tiger_learning then env._tiger_learning.pending, env._tiger_learning.baseline = {}, nil end
                -- 原生路径无需创建 Lua 词库，首次 Lua 解码会按当前字集加载。
                if lexicon_state.built then ensure_lexicon(env) end
                if ctx.refresh_non_confirmed_composition then ctx:refresh_non_confirmed_composition() end
                return
            end
            local unit = backspace.options[name]
            if unit then
                if not ctx:get_option(name) then return end
                live.syncing = true
                backspace.apply(ctx, unit)
                live.syncing = false
                if store.backspace_unit == unit then return end
                store.backspace_unit = unit
                store.revision = store.revision + 1
                save_store(store, ctx)
                return
            end
            local group = group_of[name]
            if group then
                -- Radio groups may deselect before selecting; however key_binder's
                -- toggle: s2t turns s2t off without turning s2s on, leaving the group
                -- empty. Fall back to group.default (e.g. s2s) and persist it.
                if not ctx:get_option(name) then
                    local any = false
                    for _, member in ipairs(group.options) do
                        if ctx:get_option(member) then any = true; break end
                    end
                    if any then return end
                    local fallback = group.default
                    live.syncing = true
                    apply_group(ctx, group, fallback)
                    live.syncing = false
                    if store.groups[group.path] == fallback then return end
                    store.groups[group.path] = fallback
                    store.revision = store.revision + 1
                    save_store(store, ctx)
                    return
                end
                live.syncing = true
                apply_group(ctx, group, name)
                live.syncing = false
                if store.groups[group.path] == name then return end
                store.groups[group.path] = name
                store.revision = store.revision + 1
                save_store(store, ctx)
                return
            end
            local choice = correction.level_options[name]
            if choice then
                -- Radio groups may deselect before selecting. Persist only
                -- the positive selection, never an intermediate empty group.
                if not ctx:get_option(name) then return end
            elseif name == correction.option then
                -- Keep old frontend toggle buttons working as off/medium.
                choice = ctx:get_option(name) and "medium" or "off"
            elseif defaults[name] == nil then return end
            if choice then
                local changed = store.level ~= choice or store.values[correction.option] ~= (choice ~= "off")
                live.syncing = true
                apply_level(ctx, choice)
                live.syncing = false
                if not changed then return end
                store.level = choice
                store.values[correction.option] = choice ~= "off"
            else
                local value = ctx:get_option(name)
                if store.values[name] == value then return end
                store.values[name] = value
            end
            store.revision = store.revision + 1
            -- Keep this session stale so later synchronization merges changes
            -- from other applications without overwriting unrelated choices.
            save_store(store, ctx)
        end)
    end
    function M.options.fini(env)
        local live = env._tiger_options
        if live and live.connection then live.connection:disconnect() end
        env._tiger_options = nil
    end
end)()
-- Retain Rime's native modifier timing and bindings. Only while a buffered
-- composition exists, raw-code/inline-ASCII exits must submit its displayed
-- candidate instead of the private transport marker. The schema is private;
-- neither the user's configuration nor ordinary-mode bindings are changed.
M.ascii_component = {
    func = function(key, env)
        backspace.observe(key, env.engine.context)
        local buffered = buffered_text(env.engine.context) ~= ""
        if not env.native or env.buffered ~= buffered then
            env.buffered = buffered
            local schema = env.engine.schema
            if buffered then
                local default_schema = Schema(".default")
                local defaults = default_schema.config
                local source = schema.config:get_map("ascii_composer/switch_key") and schema.config or defaults
                local private = Schema("tiger_sentence_ascii")
                local caps = schema.config:get_bool("ascii_composer/good_old_caps_lock")
                if caps == nil then caps = defaults:get_bool("ascii_composer/good_old_caps_lock") end
                private.config:set_bool("ascii_composer/good_old_caps_lock", caps or false)
                for _, name in ipairs({"Shift_L", "Shift_R", "Control_L", "Control_R",
                    "Alt_L", "Alt_R", "Super_L", "Super_R", "Caps_Lock", "Eisu_toggle"}) do
                    local path = "ascii_composer/switch_key/" .. name
                    local style = source:get_string(path) or "noop"
                    if style == "commit_code" or style == "inline_ascii" then style = "commit_text" end
                    private.config:set_string(path, style)
                end
                schema = private
            end
            env.native_schema = schema
            env.native = Component.Processor(env.engine, schema, "", "ascii_composer")
        end
        return env.native:process_key_event(key)
    end,
    fini = function(env) env.native = nil; env.native_schema = nil end
}
return M
