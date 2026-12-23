-- 短输入反查调频（原型）
--
-- 只对「短输入」（字母数 ≤ SHORT_LETTERS）记录选择次数，并按次数小幅前移；
-- 长句完全由五阶模型排序，避免局部偏好破坏整句通顺度。
--
-- 存储：用户目录 reverse_freq.txt，行格式 code<TAB>词<TAB>次数。
-- code 用规范化后的全拼音节（双拼/全拼都归一到同一个 code），切打法仍共享。
--
-- 为什么单独做成 processor：
--   lua_translator 的函数版本没有 init/fini，在翻译过程中直接 connect
--   commit_notifier 会让 librime 在引擎销毁时 SIGSEGV（已实测 139）。
--   这里用 lua_processor 的 init 连接通知器，translator 只负责登记
--   「当前反查段的 code + 候选集合」，提交时由本模块记一次选择。

local M = {}

local SHORT_LETTERS = 8
local MAX_COUNT = 8
local freq, freq_path, freq_loaded = nil, nil, false
local pending_by_engine = {}

local function engine_key(env)
    local schema = env.engine and env.engine.schema
    return schema and schema.schema_id or "default"
end

local function user_dir()
    if rime_api and type(rime_api.get_user_data_dir) == "function" then
        local directory = rime_api.get_user_data_dir()
        if directory and directory ~= "" then return directory end
    end
    return nil
end

local function load_frequency(native)
    if freq_loaded then return freq end
    freq_loaded, freq = true, {}
    local directory = user_dir()
    if not directory then return freq end
    freq_path = directory .. "/reverse_freq.txt"
    if native and tiger_native_reverse then
        local ok, data = pcall(tiger_native_reverse, "load", MAX_COUNT)
        if ok and data then freq = data; return freq end
    end
    local handle = io.open(freq_path, "rb")
    if not handle then return freq end
    for raw_line in handle:lines() do
        local line = raw_line:gsub("\r$", "")
        local code, text, count = line:match("^([^\t]+)\t([^\t]+)\t(%d+)$")
        if code and text then
            local n = tonumber(count)
            if n and n > 0 then
                local counts = freq[code]
                if not counts then counts = {}; freq[code] = counts end
                counts[text] = math.min(n, MAX_COUNT)
            end
        end
    end
    handle:close()
    return freq
end

local function save_frequency()
    if not freq_path then return end
    local temporary = freq_path .. ".tmp"
    local handle = io.open(temporary, "wb")
    if not handle then return end
    for code, counts in pairs(freq) do
        if type(code) == "string" and code ~= "" and not code:find("[\t\r\n]") then
            for text, count in pairs(counts) do
                if type(text) == "string" and text ~= "" and not text:find("[\t\r\n]") then
                    handle:write(code, "\t", text, "\t", count, "\n")
                end
            end
        end
    end
    handle:close()
    -- Windows MSVC 的 rename 在目标已存在时会失败，删除旧目标后再重试。
    local ok = os.rename(temporary, freq_path)
    if not ok then
        os.remove(freq_path)
        if not os.rename(temporary, freq_path) then
            os.remove(temporary)
        end
    end
end

local function record(code, text)
    local counts = freq[code]
    if not counts then counts = {}; freq[code] = counts end
    counts[text] = math.min((counts[text] or 0) + 1, MAX_COUNT)
    save_frequency()
end

-- 选过一次即置顶（与虎整句「选过就记住」的体感一致）：有过选择记录的词
-- 排在最前，按次数降序；没选过的仍按模型顺序。次数封顶，避免无限累积。
local function rank(items, counts)
    if not counts or not next(counts) then return items end
    local ranked = {}
    for i = 1, #items do
        local count = counts[items[i].text] or 0
        ranked[i] = {
            item = items[i],
            promoted = count > 0,
            count = count,
            order = i,
        }
    end
    table.sort(ranked, function(a, b)
        if a.promoted ~= b.promoted then return a.promoted end
        if a.count ~= b.count then return a.count > b.count end
        return a.order < b.order
    end)
    local out = {}
    for i = 1, #ranked do out[i] = ranked[i].item end
    return out
end

function M.enabled(env)
    local ok, value = pcall(function()
        return env.engine.schema.config:get_bool("tiger_sentence/reverse_frequency")
    end)
    return not ok or value ~= false
end

function M.short_enough(letters)
    return letters <= SHORT_LETTERS
end

-- translator 侧：登记本次反查段，返回排好序的候选。
function M.rank_for(env, code, items)
    local native = tiger_native_frequency and env.engine.context:get_option("tiger_native")
    local all = load_frequency(native)
    if native then
        local ok, texts, ranked = pcall(tiger_native_frequency, "rank", all, code, items)
        if ok and ranked then
            -- first 取排序后实际展示在首位的候选，确保被顶下的原首选可再次选回首位。
            local first = ranked[1] and ranked[1].text
            pending_by_engine[engine_key(env)] = { code = code, texts = texts, first = first, native = true, counts = all }
            return ranked
        end
    end
    local counts = all[code]
    local ranked = counts and rank(items, counts) or items
    local first = ranked[1] and ranked[1].text
    local texts = {}
    for i = 1, #ranked do texts[ranked[i].text] = true end
    pending_by_engine[engine_key(env)] = { code = code, texts = texts, first = first }
    return ranked
end

function M.clear_pending(env)
    pending_by_engine[engine_key(env)] = nil
end

local function process_commit(pending, input, committed)
    -- 只有「主动选了非首选」才记一次：直接空格选首选不需要调频，
    -- 也避免把「打拼音看虎码」的随手首选误记成偏好。
    local accept
    if pending.native and tiger_native_reverse then
        local ok, value = pcall(tiger_native_reverse, "accept", pending, input, committed)
        if ok then accept = value end
    end
    if accept == nil then
        accept = input:find("`", 1, true) and pending.texts[committed] and committed ~= pending.first
    end
    if accept then
        if pending.native and tiger_native_frequency then
            local ok, changed = pcall(tiger_native_frequency, "record", freq, pending.code, committed, MAX_COUNT)
            if ok and changed then
                if tiger_native_reverse and freq_path then
                    local saved, done = pcall(tiger_native_reverse, "save", freq)
                    if saved and done then return end
                end
                save_frequency()
                return
            end
        end
        record(pending.code, committed)
    end
end

function M.init(env)
    if env.conn then return end
    local context = env.engine.context
    if not context or not context.commit_notifier then return end
    local function fallback(ctx)
        local key = engine_key(env)
        local pending = pending_by_engine[key]
        if not pending then return end
        pending_by_engine[key] = nil
        local input = ctx.input or ""
        local committed = ""
        pcall(function() committed = ctx:get_commit_text() or "" end)
        process_commit(pending, input, committed)
    end
    if tiger_native_listener then
        local ok, conn = pcall(tiger_native_listener, "connect", context.commit_notifier,
            pending_by_engine, engine_key(env), process_commit, fallback, save_frequency, MAX_COUNT)
        if ok and conn then
            env.conn, env.native_listener = conn, tiger_native_listener
            return
        end
    end
    local callback = fallback
    if tiger_native_commit_callback then
        local ok, fn = pcall(tiger_native_commit_callback, pending_by_engine,
            engine_key(env), process_commit, fallback)
        if ok and type(fn) == "function" then callback = fn end
    end
    env.conn = context.commit_notifier:connect(callback)
end

function M.fini(env)
    if not env.conn then return end
    local ok, done
    if env.native_listener then
        ok, done = pcall(env.native_listener, "disconnect", env.conn)
    end
    if not (ok and done) then env.conn:disconnect() end
    env.conn, env.native_listener = nil, nil
end

function M.func()
    return 2 -- kNoop：只借 init 连接通知器，不处理按键
end

M.rank = rank
M._reset_for_test = function()
    freq, freq_path, freq_loaded = nil, nil, false
    pending_by_engine = {}
end

return M
