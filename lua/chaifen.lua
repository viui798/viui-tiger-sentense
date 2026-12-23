-- 辅助码拆分提示模块 (chaifen) - 终极整合版
local CF = {}
-- 二级缓存：schema_id -> {dict=词典实例, mode=模式, char_cache=字符拆分缓存, display_mode=显示模式}
local global_cache = {}
-- 预编译正则（复用平衡版优化）
local SPECIAL_CHAR_PATTERN = "[`*]"
local EXCLUDE_PATTERN = "^[ZVRNU/;]"
-- 局部引用内置函数（减少全局查找开销）
local utf8_len, utf8_char, table_concat = utf8.len, utf8.char, table.concat

-- 兜底：直接读 tiger_lookup.dict.yaml（每行「字<TAB>〔拆分·码〕」）。
-- ReverseLookup 依赖部署时生成的 *.reverse.bin；刚装 APK / 刚换方案时这个文件
-- 可能还没编译好（或编译失败），此时所有字都没有拆分注释。直接读 yaml 不依赖
-- reverse.bin，慢一点（一次约几十毫秒）但保证有字根。
local function load_lookup_yaml(dict_name)
    local dirs = {}
    local function add_dir(d)
        if type(d) == "string" and d ~= "" then dirs[#dirs + 1] = d end
    end
    if rime_api then
        pcall(function() add_dir(rime_api.get_user_data_dir()) end)
        pcall(function() add_dir(rime_api.get_shared_data_dir()) end)
    end
    local table_out = {}
    local count = 0
    for _, dir in ipairs(dirs) do
        for _, rel in ipairs({ dict_name .. ".dict.yaml", "lua/" .. dict_name .. ".dict.yaml" }) do
            local f = io.open(dir .. "/" .. rel, "r")
            if f then
                local in_body = false
                for raw_line in f:lines() do
                    local line = raw_line:gsub("\r$", "")
                    if line == "..." then
                        in_body = true
                    elseif (in_body or line:find("\t", 1, true)) and line ~= "" and line:sub(1, 1) ~= "#" then
                        local char, rest = line:match("^(.-)\t(.*)$")
                        if char and #char > 0 and rest and rest ~= "" then
                            -- 只收单字条目：多字词条在这里用不到
                            if utf8.len(char) == 1 then
                                if not table_out[char] then count = count + 1 end
                                table_out[char] = rest
                            end
                        end
                    end
                end
                f:close()
                if count > 0 then return table_out, count end
            end
        end
    end
    return nil, 0
end

-- 【按方案缓存初始化】支持多方案无缝切换
function CF.init(env)
    local schema_id = env.engine.schema.schema_id
    local schema_config = env.engine.schema.config

    -- 方案已缓存则直接复用，避免重复加载词典
    local entry = global_cache[schema_id]
    if not entry then
        local char_word_dict = schema_config:get_string("char_word/dictionary")
        -- 匹配词典模式
        local mode, dict_name
        if char_word_dict == "wubici" then
            mode = "wubi"
            dict_name = "wubi_lookup"
        else
            mode = "tiger"
            dict_name = "tiger_lookup"
        end
        -- 初始化方案缓存项
        entry = {
            dict_name = dict_name,
            dict = nil,
            mode = mode,
            char_cache = {}, -- 字符拆分结果缓存（只存查到的结果）
            display_mode = schema_config:get_string("enum/chaifen") or "all"
        }
        local ok, dict = pcall(ReverseLookup, dict_name)
        entry.dict = (ok and dict) or nil
        if not entry.dict then
            -- reverse.bin 缺失/未编译好：直接读 yaml 兜底，保证有字根
            local map, n = load_lookup_yaml(dict_name)
            if map then
                entry.fallback = map
                entry.fallback_count = n
            end
            entry.nextRetryAt = os.time() + 5
        end
        global_cache[schema_id] = entry
    elseif not entry.dict and os.time() >= (entry.nextRetryAt or 0) then
        -- 上次初始化时词典还没部署好（刚装 APK / 刚部署方案，reverse db 还没生成），
        -- ReverseLookup 会返回 nil 甚至抛错；以前这个结果被永久缓存，导致整场会话
        -- （甚至整个进程）所有候选都没有拆分注释。
        -- 现在失败不写死：最多每 5 秒重试一次，词典就绪后自动恢复。
        local ok, dict = pcall(ReverseLookup, entry.dict_name or "tiger_lookup")
        if ok and dict then
            entry.dict = dict
            entry.fallback = nil
            entry.char_cache = {}
        else
            if not entry.fallback then
                local map, n = load_lookup_yaml(entry.dict_name or "tiger_lookup")
                if map then
                    entry.fallback = map
                    entry.fallback_count = n
                end
            end
            entry.nextRetryAt = os.time() + 5
        end
    end

    -- 挂载当前方案缓存到环境变量
    env.current_cache = entry
end

-- 【带字符缓存的单字拆分】核心性能优化点
-- 注意：只缓存查到拆分的结果。早期实现把「查不到 → 原字」也写进缓存，
-- 若第一次查询发生在词典还没编译好/刚部署完的瞬间（lookup 返回 nil），
-- 这个字就会在整个会话里永远没有字根。失败结果不缓存，下次自然重查。
local function process_single_char(cache, char)
    -- 命中缓存直接返回，避免重复查询词典
    local cached = cache.char_cache[char]
    if cached then
        return cached
    end
    local result = nil
    if cache.dict then
        -- 词典对象在部署中被替换时 lookup 可能抛错，别让一个字的异常打断整排候选
        local ok, value = pcall(function() return cache.dict:lookup(char) end)
        if ok then result = value end
    end
    if not result or result == "" then
        -- 词典查不到（或 lookup 抛错）：第一次遇到时懒加载 yaml 兜底，之后复用。
        -- 正常情况下 reverse.bin 可用、这里不会触发，也不占内存。
        if not cache.fallback and not cache.fallbackTried then
            cache.fallbackTried = true
            local map, n = load_lookup_yaml(cache.dict_name or "tiger_lookup")
            if map then
                cache.fallback = map
                cache.fallback_count = n
            end
        end
        if cache.fallback then
            result = cache.fallback[char]
        end
    end
    if result and result ~= "" then
        cache.char_cache[char] = result -- 只缓存成功结果
        return result
    end
    return char
end

function CF.run(cand, env)
    local cache = env.current_cache
    if not cache or (not cache.dict and not cache.fallback) or #cand.text == 0 then
        return nil
    end

    -- 单字处理：所有模式都支持
    if utf8_len(cand.text) == 1 then
        local append = process_single_char(cache, cand.text)
        return append ~= cand.text and append or nil
    end

    -- 多字处理：按显示模式过滤（短路判断减少分支）
    if cache.display_mode ~= "all" then
        return nil
    end

    -- 混输整句（如「他觊觎她的美貌」）不逐字拆：注释会挤满整排候选。
    -- 仅在反查段内生效，避免 _G.tiger_mixed_active 残留影响后续普通虎码整句。
    if env._cf_in_yin and _G.tiger_mixed_active and (utf8_len(cand.text) or 0) > 4 then
        return nil
    end

    local parts = {}
    local has_chaifen = false
    -- 用utf8.codes高效遍历字符（复用平衡版优化）
    for _, code in utf8.codes(cand.text) do
        local char = utf8_char(code)
        local part = process_single_char(cache, char)
        table.insert(parts, part)
        if part ~= char then
            has_chaifen = true
        end
    end

    return has_chaifen and table_concat(parts, " ") or nil
end

-- 清理当前方案的字符缓存（按需调用）
function CF.clear_char_cache(schema_id)
    if global_cache[schema_id] then
        global_cache[schema_id].char_cache = {}
    end
end

local ZH = {}

-- 【短路判断优化】初始化上下文配置，减少无效计算
function ZH.init(env, seg_hint)
    local context = env.engine.context
    env.chaifen_enabled = false
    env._cf_in_yin = false

    -- 优先级0：虎码 + 拼音混输候选不显示拆分（省 ReverseLookup 开销，也避免长句注释噪音）
    -- seg_hint：aux_filter.tags_match(seg, env) 会把手上的当前段传进来；
    -- tags_match 阶段 context.composition 可能还没就绪，back() 取不到，靠 hint 兜底。
    local seg = seg_hint or context.composition:back()
    if seg and seg:has_tag("mixed") then
        return
    end

    local in_yin = seg and (seg:has_tag("yin_add_user") or seg:has_tag("yin_flypy") or
        seg:has_tag("yin_qp") or seg:has_tag("yin_zrm") or
        seg:has_tag("yin_mspy") or seg:has_tag("yin_sogou") or
        seg:has_tag("rvlk1") or seg:has_tag("rvlk2"))
    if in_yin then
        env._cf_in_yin = true
    end

    -- 优先级1：直接检查开关选项（最快路径）
    if context:get_option("chaifen") then
        env.chaifen_enabled = true
        return
    end

    -- 优先级2：检查激进词模式 / 反查段
    -- 五个反查打法在 tiger_sentence 里挂的是 yin_flypy / yin_qp / yin_zrm /
    -- yin_mspy / yin_sogou（extra_tags 才是 yin_add_user），一并放行避免丢失字根。
    if in_yin then
        env.chaifen_enabled = true
        return
    end

    -- 优先级3：检查特殊字符（预编译正则提速）
    local preedit = context:get_preedit().text
    if #preedit == 0 or not preedit:find(SPECIAL_CHAR_PATTERN) then
        return
    end

    -- 最终判断：排除指定前缀
    env.chaifen_enabled = not preedit:find(EXCLUDE_PATTERN)
end

function ZH.tags_match(seg, env)
    env._cf_seg = seg
    ZH.init(env, seg)
    return env.chaifen_enabled == true
end

function ZH.func(input, env)
    -- 初始化方案缓存（多方案兼容）
    CF.init(env)
    -- 优先取当前 composition 末段，仅在取不到时回退到 tags_match 缓存的段
    local seg = nil
    pcall(function() seg = env.engine.context.composition:back() end)
    if not seg then seg = env._cf_seg end
    env._cf_seg = nil
    ZH.init(env, seg)

    -- 未启用则直接透传候选词，减少后续开销
    if not env.chaifen_enabled then
        for cand in input:iter() do
            yield(cand)
        end
        return
    end

    -- 启用状态下处理候选词（保留上游已有注释，如 ✨ / 〔自造词〕 / 拼音）
    for cand in input:iter() do
        local cf_comment = CF.run(cand, env)
        if cf_comment then
            local g = cand:get_genuine()
            local existing = g.comment
            if existing and existing ~= "" then
                g.comment = existing .. " " .. cf_comment
            else
                g.comment = cf_comment
            end
        end
        yield(cand)
    end
end

-- 对外暴露清理缓存接口（按需调用，比如词典更新后）
return {
    CF = CF,
    ZH = ZH,
    func = ZH.func,
    tags_match = ZH.tags_match,
    clear_char_cache = CF.clear_char_cache
}
