-- 三方案输入统计。模拟真实按键、通知、提前上屏和有界历史，
-- 核对连续计时、滚动极速、按键分类、会话隔离、旧档迁移和存档体积。
-- 运行：lua tools/test_input_statistics.lua .
local repo = arg[1] or "."
package.path = repo .. "/lua/?.lua;" .. package.path

local checks = 0
local function check(ok, message)
    checks = checks + 1
    assert(ok, message)
end

-- ── 仿真环境 ────────────────────────────────────────────────
local tmpbase = os.getenv("TMPDIR") or "/tmp"
local userdir = tmpbase .. "/tiger-stats-test-" .. tostring(os.time()) .. "-" .. tostring(math.random(1e6))
os.execute("mkdir -p '" .. userdir .. "/lua'")

local clock = 1000000
rime_api = {
    get_user_data_dir = function() return userdir end,
    get_distribution_code_name = function() return "Squirrel" end,
    get_distribution_version = function() return "1.0.0" end,
    get_time_ms = function() return clock end,
}

local yielded = {}
Candidate = function(_, _, _, text) return { text = text } end
yield = function(c) yielded[#yielded + 1] = c end

local function signal()
    local handlers = {}
    return {
        connect = function(_, fn) handlers[#handlers + 1] = fn; return { disconnect = function() end } end,
        emit = function(_, ...) for _, fn in ipairs(handlers) do fn(...) end end,
    }
end

local S, ctx, env, history

local function key(kc)
    return {
        keycode = kc,
        repr = function() return kc < 128 and string.char(kc) or "" end,
        release = function() return false end,
        ctrl = function() return false end,
        alt = function() return false end,
        super = function() return false end,
    }
end

local function new_session(id, keep_file)
    if S then S.fini(env) end
    package.loaded["input_statistics"] = nil
    history = {}
    ctx = {
        input = "",
        composing = false,
        commit_notifier = signal(),
        update_notifier = signal(),
        property_update_notifier = signal(),
        get_commit_text = function(self) return self._commit or "" end,
        is_composing = function(self) return self.composing end,
        get_property = function() return nil end,
        commit_history = {
            to_table = function()
                local t = {}
                for i, r in ipairs(history) do t[i] = { type = r.type, text = r.text } end
                return t
            end,
        },
    }
    env = { engine = { context = ctx, schema = { schema_id = id, schema_name = "仿真" } } }
    if not keep_file then
        os.remove(userdir .. "/lua/input_stats_" .. id .. ".lua")
    end
    S = require("input_statistics")
    S.init(env)
end

local function tick(ms) clock = clock + (ms or 100) end

local function press(ch, ms)
    tick(ms or 100)
    S.processor(key(string.byte(ch)), env)
    ctx.input = ctx.input .. ch
    ctx.composing = true
    ctx.update_notifier:emit(ctx)
    S.func(ctx.input, { start = 0, _end = #ctx.input }, env)
end

local function press_key(kc, ms)
    tick(ms or 100)
    S.processor(key(kc), env)
    S.func(ctx.input, { start = 0, _end = #ctx.input }, env)
end

local function commit(text, ctype, ms, segment_text)
    tick(ms or 100)
    S.processor(key(0x20), env) -- 空格上屏
    history[#history + 1] = { type = ctype or "sentence", text = segment_text or text }
    ctx.input = ""
    ctx.composing = false
    ctx._commit = text
    ctx.commit_notifier:emit(ctx)
    ctx.update_notifier:emit(ctx)
end

local function report(cmd)
    yielded = {}
    S.func(cmd, { start = 0, _end = #cmd }, env)
    return (yielded[1] and yielded[1].text or ""):gsub("\r\n", "\n")
end

local function saved(id)
    local e = {}
    local f = loadfile(userdir .. "/lua/input_stats_" .. id .. ".lua", "t", e)
    if not f then return nil end
    f()
    return e.input_stats
end

-- ── ① 生词判定：只有 >3s 卡壳的词才进生词本 ──────────────────
new_session("t_words")
press("w", 100); press("o", 100); commit("我们")
tick(500)
press("t", 100); press("a", 100); commit("他")
tick(5000)
press("s", 100); press("h", 100); press("u", 100); commit("书")
S.fini(env)
local st = saved("t_words")
local words = {}
for k in pairs(st.newWords.words) do words[#words + 1] = k end
check(#words == 1 and words[1] == "书", "只有卡壳后的「书」应记入生词本，实际：" .. table.concat(words, ","))
check(st.newWords.startTime > 1500000000 and st.newWords.startTime < 4102444800,
    "生词起始时间必须是秒级时间戳，实际：" .. tostring(st.newWords.startTime))

-- ② 计入两次上屏间的首键间隔，空闲超过 5 秒则暂停。
new_session("t_speed")
for _ = 1, 6 do
    press("w", 1200); press("o", 1200); commit("我们")
end
S.fini(env)
local sp = saved("t_speed")
local t = sp.daily.timing
check(t.ms == 1300 + 5 * 2500, "首轮从首键起算，此后间隔不可丢失")
check(t.chars == 12 and t.keys == 18, "六个双字词，含六个空格")
check(t.peak.spd == 48, "10 秒窗口内应有 4 个双字词")

new_session("t_idle")
press("t", 400); press("a", 400); press("m", 400)
tick(600 * 1000) -- 候选窗挂 10 分钟再上屏
commit("他们")
S.fini(env)
local si = saved("t_idle")
check(si.daily.timing.ms == 800, "挂着候选窗发呆的轮次不应进入平均速度")
check(si.daily.count == 1 and si.daily.length == 2, "发呆轮次仍应计上屏次数与字数")

-- ── ③ 击键/码长：选重数字与空格计击键，不计码长 ─────────────────────────
new_session("t_keys")
press("a"); press("b"); press("c"); press("d")
press_key(string.byte("2")) -- 数字选重
commit("测")
local rep = report("//11")
S.fini(env)
local sk = saved("t_keys")
check(sk.daily.totalCodeLenWithoutSpace == 4, "码长应为 4（不含选重键），实际 " .. sk.daily.totalCodeLenWithoutSpace)
check(sk.daily.keyTouchCnt == 6, "击键应为 6（含空格/数字），实际 " .. sk.daily.keyTouchCnt)
check(rep:find("退格0次", 1, true) ~= nil, "选重与空格不应算退格：" .. rep:gsub("\n", " | "))
check(rep:find("码长4.0", 1, true) ~= nil, "面板码长应为 4.0：" .. rep:gsub("\n", " | "))

-- ── ④ 非汉字上屏：计键归零，不串到下一个词 ──────────────────
new_session("t_leak")
press("t"); press("e"); press("s"); press("t")
commit("test") -- 英文提交（不统计）
tick(2000)
press("a"); press("b"); press("c"); press("d")
commit("测")
S.fini(env)
local sl = saved("t_leak")
check(sl.daily.totalCodeLenWithoutSpace == 4, "英文按键不应串进中文码长，实际 " .. sl.daily.totalCodeLenWithoutSpace)
check(sl.daily.keyTouchCnt == 5, "英文按键不应串进击键，实际 " .. sl.daily.keyTouchCnt)
check(sl.daily.timing.chars == 1 and sl.daily.timing.ms == 400, "计时不应包含英文段")

-- ── ⑤ 存档体积：2000 次上屏后数组有界 ──────────────────────
new_session("t_size")
for _ = 1, 2000 do
    press("a", 400); press("b", 400); commit("测")
end
S.fini(env)
local f = io.open(userdir .. "/lua/input_stats_t_size.lua")
local data = f:read("*a")
f:close()
local zs = saved("t_size")
check(#zs.daily.avgGaps <= 150, "avgGaps 应截尾到 150 以内，实际 " .. #zs.daily.avgGaps)
check(#data < 80 * 1024, "统计文件应小于 80KB，实际 " .. string.format("%.1fKB", #data / 1024))
check(zs.daily.count == 2000 and zs.daily.length == 2000, "计数不应受截尾影响")

-- ── ⑥ 旧存档迁移：清脏生词、截尾数组、扣掉空格误触 ──────────
os.remove(userdir .. "/lua/input_stats_legacy.lua")
local legacy = [[
input_stats = {
  ["daily"] = {
    ["count"] = 100, ["length"] = 200,
    ["fastest"] = { ["spd"] = 900, ["keyTouchSpd"] = 0, ["avgCodeLen"] = 0 },
    ["ts"] = 0,
    ["lengths"] = { [1] = 100 },
    ["codeLengths"] = { [4] = 100 },
    ["avgGaps"] = { [1] = 30697, [2] = 1.3, [3] = 1.3, [4] = 600 },
    ["avgCnts"] = { [1] = 1, [2] = 2, [3] = 2, [4] = 2 },
    ["avgCodeLen"] = { [1] = 4, [2] = 8, [3] = 8, [4] = 8 },
    ["keyTouchCnt"] = 900, ["totalCodeLenWithoutSpace"] = 400
  },
  ["weekly"]  = { ["count"] = 0, ["length"] = 0, ["fastest"] = { ["spd"] = 0, ["keyTouchSpd"] = 0, ["avgCodeLen"] = 0 }, ["ts"] = 0, ["lengths"] = {}, ["codeLengths"] = {}, ["avgGaps"] = {}, ["avgCnts"] = {}, ["avgCodeLen"] = {}, ["keyTouchCnt"] = 0, ["totalCodeLenWithoutSpace"] = 0 },
  ["monthly"] = { ["count"] = 0, ["length"] = 0, ["fastest"] = { ["spd"] = 0, ["keyTouchSpd"] = 0, ["avgCodeLen"] = 0 }, ["ts"] = 0, ["lengths"] = {}, ["codeLengths"] = {}, ["avgGaps"] = {}, ["avgCnts"] = {}, ["avgCodeLen"] = {}, ["keyTouchCnt"] = 0, ["totalCodeLenWithoutSpace"] = 0 },
  ["yearly"]  = { ["count"] = 0, ["length"] = 0, ["fastest"] = { ["spd"] = 0, ["keyTouchSpd"] = 0, ["avgCodeLen"] = 0 }, ["ts"] = 0, ["lengths"] = {}, ["codeLengths"] = {}, ["avgGaps"] = {}, ["avgCnts"] = {}, ["avgCodeLen"] = {}, ["keyTouchCnt"] = 0, ["totalCodeLenWithoutSpace"] = 0 },
  ["logVer"] = 4,
  ["daily_max"] = 2,
  ["newWords"] = { ["startTime"] = 1000000, ["words"] = { ["的"] = 1, ["我们"] = 1, ["是"] = 1 } },
  ["deviceType"] = "💻",
  ["progressBarSkinIdx_word"] = 1,
  ["progressBarSkinIdx_code"] = 1
}
]]
local lf = assert(io.open(userdir .. "/lua/input_stats_legacy.lua", "w"))
lf:write(legacy)
lf:close()
new_session("legacy", true)
check(saved("legacy").daily.keyTouchCnt == 800, "旧档迁移应在初始化时立即写盘")
rep = report("//11")
S.fini(env)
local lg = saved("legacy")
check(#lg.daily.avgGaps == 2, "只保留 2 个可信样本（1.3s×2），实际 " .. #lg.daily.avgGaps)
check(math.abs(lg.daily.avgGapSum - 2.6) < 1e-6, "累计时长应按保留样本重算")
check(lg.daily.fastest.spd == 0, "900 字/分的脏极速应清掉")
check(lg.daily.keyTouchCnt == 800, "旧口径的 100 次上屏空格应从击键里扣掉")
check(next(lg.newWords.words) == nil, "旧的脏生词本应清空")
check(rep:find("生词本现有  0", 1, true) ~= nil or rep:find("生词本现有 0", 1, true) ~= nil,
    "面板应显示 0 个生词：" .. rep:gsub("\n", " | "))

-- 再次启动不能把「全周期累计和」按尾部 120 个样本重算（否则平均速度会漂移）
local stats_path = userdir .. "/lua/input_stats_legacy.lua"
local marker = assert(io.open(stats_path, "a"))
marker:write("\n-- unchanged\n")
marker:close()
new_session("legacy", true)
S.fini(env)
local unchanged = assert(io.open(stats_path, "r"))
check(unchanged:read("*a"):find("-- unchanged", 1, true), "无变化的统计档案不应重写")
unchanged:close()
local lg2 = saved("legacy")
check(lg2.daily.avgGapSum == lg.daily.avgGapSum and lg2.daily.avgCntSum == lg.daily.avgCntSum,
    "重复启动后累计和应保持不变")

local dirty = assert(io.open(stats_path, "a"))
dirty:write("\ninput_stats.daily.fastest.spd = 999\ninput_stats.yearly.avgCnts = nil\n")
dirty:close()
new_session("legacy", true)
local cleaned = saved("legacy")
check(cleaned.daily.fastest.spd == 0 and type(cleaned.yearly.avgCnts) == "table",
    "新档中不同周期的异常数据都应立即修复")
S.fini(env)

-- 真实 librime 的历史只保留最近 20 条，同字连打不能依赖快照变化。
new_session("repeat_commit")
for i = 1, 25 do
    press("a")
    if #history == 20 then table.remove(history, 1) end
    commit("来")
end
S.fini(env)
local repeated = saved("repeat_commit")
check(repeated.daily.count == 25 and repeated.career.total == 25, "满历史队列仍要逐次计正式提交")

local function early(text, tail)
    if #history == 20 then table.remove(history, 1) end
    history[#history + 1] = { type = "raw", text = text }
    ctx.input = tail
    ctx.composing = tail ~= ""
    ctx.update_notifier:emit(ctx)
end

new_session("tiger_sentence")
press("v"); press("p")
for i = 1, 30 do
    local tail = i == 30 and "a" or "v"
    press(tail); early("刘", tail)
    if i < 30 then press("p") end
end
press("b"); commit("交")
S.fini(env)
local long = saved("tiger_sentence")
check(long.daily.count == 1 and long.daily.length == 31 and long.daily_max == 31,
    "反复提前上屏的相同前缀与最后候选应合成一条")
check(long.daily.totalCodeLenWithoutSpace == 62 and long.yearly.length == 31, "提前上屏码长或年度字数错误")

new_session("cancel")
press("v"); press("p"); press("a"); early("刘", "a")
ctx.input, ctx.composing = "", false
ctx.update_notifier:emit(ctx)
press("a"); commit("来")
press(","); commit("，", "punct")
press("a"); press("b")
ctx.input, ctx.composing = "", false
ctx.update_notifier:emit(ctx)
press("a"); commit("来")
S.fini(env)
local cancelled = saved("cancel")
check(cancelled.daily.lengths[1] == 3 and cancelled.daily.count == 3, "已上屏的字应在取消尾码时独立结算")
check(cancelled.daily.codeLengths[1] == 2, "标点和完全取消的编码不应污染下轮")

new_session("exit")
press("v"); press("p"); press("a"); early("刘", "a")
S.fini(env)
check(saved("exit").daily.length == 1, "销毁会话时应结算已提前上屏的部分")

-- 多个会话共用同一份 require 缓存，旧窗口仍可继续输入。
new_session("first")
press("a"); commit("来"); press("b")
local function peer(id)
    local other = {input="", commit_notifier=signal(), update_notifier=signal(),
        commit_history={to_table=function() return {} end},
        get_commit_text=function() return "我们" end, is_composing=function() return false end}
    local e = {engine={context=other, schema={schema_id=id}}}
    S.init(e)
    S.processor(key(string.byte("a")), e)
    other.commit_notifier:emit(other)
    return e
end
local other = peer("second")
local same = peer("first")
press("c"); commit("否")
S.fini(other); S.fini(same); S.fini(env)
local one, two = saved("first"), saved("second")
check(two.daily.length == 2 and two.career.total == 2, "新方案不得继承其他方案的统计")
check(one.daily.length == 4 and one.daily.count == 3 and one.daily.codeLengths[2] == 1,
    "同方案跨会话共享累计值，未完成的编码应独立")

local previous = assert(io.open(userdir .. "/lua/input_stats_first.lua", "a"))
previous:write("\ninput_stats.daily.ts = 1\n")
previous:close()
new_session("first", true)
check(report("//1"):find("今天还没开始", 1, true), "跨日首次查询不得显示昨天的记录")
press("a"); commit("来")
S.fini(env)
check(saved("first").daily.length == 1 and saved("first").career.total == 5, "跨日重置不能影响生涯")

-- 每秒 5 键，模拟三方案同样节奏。首键是可观测时间的起点。
for _, id in ipairs({"tiger", "tigress", "tiger_sentence"}) do
    for _, n in ipairs({1, 2, 4, 8}) do
        new_session(id)
        local chars = math.max(1, n // 2)
        for i = 1, 100 do
            for j = 1, n do press("a", 200) end
            commit(string.rep("来", chars), nil, 200)
        end
        local panel = report("//11")
        S.fini(env)
        local d = saved(id).daily
        local m = d.timing
        local keys = 100 * (n + 1)
        check(m.ms == (keys - 1) * 200 and m.keys == keys and m.chars == 100 * chars, id .. " 连续输入计时错误")
        check(d.totalCodeLenWithoutSpace == 100 * n and m.backs == 0, id .. " 空格不能计入码长")
        check(panel:find(string.format("💫 %.1f  击键5.0", m.chars * 60000 / m.ms), 1, true), id .. " 平均分速或击键错误")
        check(m.peak.spd == math.ceil(50 / (n+1)) * chars * 6 and m.peak.keyTouchSpd == 5,
            id .. " 必须严格截取最近 10 秒，不能取整轮")
    end
    new_session(id)
    press("a"); press("b"); press_key(0xff08); press("c"); press_key(0xff09); commit("交")
    check(report("//1"):find("退格1次（退格率16.7%）", 1, true), id .. " 退格率分母应含 Tab 和空格")
    S.fini(env)
    local d = saved(id).daily
    check(d.timing.keys == 6 and d.timing.backs == 1 and d.totalCodeLenWithoutSpace == 3,
        id .. " 退格和编码应分开计数")
end

for _, id in ipairs({"tiger", "tigress"}) do
    new_session(id)
    press("a"); press_key(0x3b); press_key(0x32, 0) -- key_binder 立即转发
    ctx.input, ctx.composing, ctx._commit = "", false, "那个"
    ctx.commit_notifier:emit(ctx)
    ctx.update_notifier:emit(ctx)
    press("a"); press_key(0xff08)
    ctx.input, ctx.composing = "", false
    ctx.update_notifier:emit(ctx)
    S.fini(env)
    local d = saved(id).daily
    check(d.timing.keys == 4 and d.timing.backs == 1 and d.totalCodeLenWithoutSpace == 1,
        id .. " 选重转发不重复，删空仍算一次退格")
end

new_session("threshold")
press("a"); commit("来", nil, 5000)
press("a", 5001); commit("来", nil, 200)
S.fini(env)
check(saved("threshold").daily.timing.ms == 5200, "仅超过 5 秒的间隔暂停")
new_session("speed_window")
for i = 1, 6 do press("a", 500); commit("来", nil, 500) end
tick(6000)
for i = 1, 6 do press("a", 500); commit("来", nil, 500) end
check(report("//11"):find("⚡ 0.0", 1, true), "两个 5.5 秒输入段不得拼成极速")
S.fini(env)
local paused = saved("speed_window").daily.timing
check(paused.ms == 11000 and paused.peak.spd == 0, "停顿不得占用有效时间")
new_session("speed_window", true)
for i = 1, 11 do press("a", 500); commit("来", nil, 500) end
S.fini(env)
local speed = saved("speed_window").daily.timing
check(speed.peak.spd == 60 and speed.ms == 21500, "重启应保留累计时间，不延续旧窗口")
local day = assert(io.open(userdir .. "/lua/input_stats_speed_window.lua", "a"))
day:write("\ninput_stats.daily.ts = 1\n")
day:close()
new_session("speed_window", true)
press("a"); press("b", 900); commit("交")
S.fini(env)
local window = saved("speed_window")
check(window.daily.timing.peak.spd == 0 and window.yearly.timing.peak.spd == 60, "日极速不得借用昨日样本")

new_session("early_clock")
for i = 1, 12 do press("a", 1000); early("来", "a") end
commit("交", nil, 1000)
S.fini(env)
local early_stats = saved("early_clock").daily
check(early_stats.timing.peak.spd == 60 and early_stats.timing.chars == 13 and early_stats.count == 1,
    "提前上屏按实际输出时间进入窗口，不能全部堆到末键")

new_session("clear_peak")
for i = 1, 12 do press("a", 500); commit("来", nil, 500) end
report("//07")
press("a", 500); commit("来", nil, 500)
S.fini(env)
local cleared = saved("clear_peak").daily
check(cleared.timing.peak.spd == 0 and cleared.timing.keys == 26, "清除极速不能带回旧窗口或清除累计按键")

-- 同一组可手算的输入，逐项核对四个周期、数字指令和字母别名。
local function contains(panel, text)
    check(panel:find(text, 1, true), "报告缺少 " .. text .. "，实际 " .. panel)
end
for _, id in ipairs({"tiger", "tigress", "tiger_sentence"}) do
    new_session(id)
    for i, text in ipairs({"来", "我们", "输入法", "芝士虎整"}) do
        for _ = 1, i do press("a", 500) end
        commit(text, nil, 500)
    end
    for i, alias in ipairs({"rtj", "ztj", "ytj", "ntj"}) do
        local title = ({"今日", "本周", "本月", "年度"})[i]
        for _, cmd in ipairs({"//"..i, "/"..alias, "//"..i..i, "/"..alias.."j"}) do
            local panel = report(cmd)
            contains(panel, title .. "打字")
            contains(panel, "💫 92.3  击键2.2  码长1.0")
            contains(panel, "退格0次（退格率0.0%）")
            for _, field in ipairs({"单字10%", "双字20%", "多字70%", "1码25%", "2码25%", "3码25%", "其它25%"}) do
                contains(panel, field)
            end
            if cmd:sub(-1) == cmd:sub(-2,-2) then
                contains(panel, "上屏4次·⌨️输入10字")
                contains(panel, title .. "状态")
                contains(panel, "累计输入  10 字")
                contains(panel, "10 / 100 EXP")
                contains(panel, "迅捷：S+  🎯精准：S+  📚博学：C")
            else
                contains(panel, "4次·⌨️10字")
            end
        end
    end
    contains(report("//6"), "累计输入：10 字")
    contains(report("/scj"), "凡键境")
    contains(report("//60"), "皮肤")
    S.fini(env)
    local state = saved(id)
    check(state.daily_max == 4 and state.career.total == 10, "最长上屏与生涯字数")
    for _, period in ipairs({"daily","weekly","monthly","yearly"}) do
        local d = state[period]
        check(d.count == 4 and d.length == 10 and d.totalCodeLenWithoutSpace == 10, "报告不得污染存档")
        check(d.timing.ms == 6500 and d.timing.keys == 14 and d.timing.chars == 10, "各周期时间和字数")
        for i = 1, 4 do check(d.lengths[i] == 1 and d.codeLengths[i] == 1, "词长或码长分布错误") end
    end

    new_session(id)
    press("a")
    history[1] = {type="table",text="来"}
    commit("来，", "punct", 100, "，")
    -- 真实 commit_history 单独保存尾标点，通知发送合并后的文字。
    S.fini(env)
    local combined = saved(id).daily
    check(combined.length == 1 and combined.timing.keys == 2, "标点顶屏漏记")

    new_session(id)
    press("a"); press_key(0xff08)
    ctx.input, ctx.composing = "", false
    ctx.update_notifier:emit(ctx)
    local empty = report("//11")
    contains(empty, "退格1次（退格率50.0%）")
    check(not empty:find("多字100%",1,true) and not empty:find("其它100%",1,true), "空分布不应显示100%")
    S.fini(env)
end

for _, id in ipairs({"tiger","tigress"}) do
    new_session(id)
    for _ = 1, 4 do press("a") end
    press_key(string.byte("b")) -- 触发四码上屏，旧 input 尚未被清掉
    ctx._commit = "卍"
    ctx.commit_notifier:emit(ctx)
    ctx.input, ctx.composing = "", false
    ctx.update_notifier:emit(ctx)
    ctx.input, ctx.composing = "b", true
    ctx.update_notifier:emit(ctx)
    press("c"); commit("词")
    S.fini(env)
    local d = saved(id).daily
    check(d.codeLengths[4] == 1 and d.codeLengths[2] == 1 and d.timing.keys == 7, "第五码应归下一组且只计一次")
end

-- 生词本是当前记录。清理只影响相应数据，跨等级时按级内经验显示。
new_session("career")
press("a"); commit(string.rep("甲",99))
contains(report("//6"), "99 / 100 EXP")
press("b",3000); commit("乙")
contains(report("//5"), "共记录到生字/词 1 个")
contains(report("/sztj"), "乙")
contains(report("//6"), "Lv.2")
contains(report("//6"), "0 / 200 EXP")
press("b"); commit("乙")
contains(report("//5"), "暂时没有")
press("c",3000); commit("丙")
report("//08")
contains(report("//5"), "暂时没有")
contains(report("//6"), "累计输入：102 字")
report("//09")
S.fini(env)
new_session("career",true)
contains(report("//6"), "累计输入：102 字")
contains(report("//1"), "还没开始")
press("a"); commit("来")
S.fini(env)
check(saved("career").career.total == 103 and saved("career").daily.length == 1, "清统计后重启保留生涯")

-- 2026-12-31（周四）到 2027-01-01（周五）是同一周，到周一换周。
local real_date = os.date
local function date_at(day)
    os.date = function(fmt, stamp)
        if fmt == "*t" and stamp == nil then return real_date("*t", day) end
        return real_date(fmt, stamp)
    end
end
date_at(os.time{year=2026,month=12,day=31,hour=23})
new_session("calendar")
press("a"); commit("来")
date_at(os.time{year=2027,month=1,day=1,hour=1})
contains(report("//1"), "还没开始")
contains(report("//2"), "1次·⌨️1字")
contains(report("//3"), "还没有记录")
contains(report("//4"), "还没有记录")
press("b"); commit("我们")
date_at(os.time{year=2027,month=1,day=4,hour=1})
contains(report("//2"), "还没有记录")
press("c"); commit("天")
S.fini(env)
os.date = real_date
local cal = saved("calendar")
check(cal.daily.length == 1 and cal.weekly.length == 1 and cal.monthly.length == 3
    and cal.yearly.length == 3 and cal.career.total == 4, "跨周、月、年不应互相覆盖")

-- 四码直出由更早注册的 update 回调清空上下文，历史满 20 条后快照不变。
for _, id in ipairs({"tiger","tigress"}) do
    new_session(id)
    ctx.get_option = function(_, name) return name == "four_code_commit" end
    local text = id == "tiger" and "卍" or "疯疯癫癫"
    for _ = 1, 25 do
        press("a"); press("a"); press("a"); press_key(string.byte("a"))
        early(text, "")
        ctx.update_notifier:emit(ctx)
    end
    S.fini(env)
    local d = saved(id).daily
    check(d.count == 25 and d.length == 25 * utf8.len(text) and d.codeLengths[4] == 25,
        id .. " 四码直出重复历史时漏记")
    check(d.timing.keys == 100 and d.timing.chars == d.length, "四码直出计时和字数不符")
end

-- 段位与境界是两套独立阈值。满级后不应显示虚构的下一等级。
new_session("levels")
press("a"); commit("来")
S.fini(env)
local function career_at(total)
    local file = assert(io.open(userdir .. "/lua/input_stats_levels.lua", "a"))
    file:write("\ninput_stats.career.total = ", total, "\n")
    file:close()
    new_session("levels", true)
    local panel = report("//6")
    if total >= 1300000 then
        contains(panel, "已满级")
        contains(report("//11"), "已满级")
    end
    S.fini(env)
    return panel
end
for level, base in ipairs({0,100,300,600,1000,2000,4000,7000,12000,20000,35000,55000,
        80000,120000,180000,280000,420000,620000,900000,1300000}) do
    check(tonumber(career_at(base):match("Lv%.(%d+)")) == level, "等级起点错误")
    if level > 1 then
        check(tonumber(career_at(base-1):match("Lv%.(%d+)")) == level-1, "提前升级")
    end
end
for i, base in ipairs({0,10000,50000,200000,1000000,5000000,10000000}) do
    contains(career_at(base), ({"凡键境","熟键境","飞键境","御码境","通玄境","码圣境","码仙境"})[i])
end

os.execute("rm -rf '" .. userdir .. "'")
print(string.format("input_statistics: %d checks passed", checks))
