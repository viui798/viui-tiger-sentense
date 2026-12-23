-- 虎整句全字集生僻字分页索引回归测试
-- 验证：
--   1. common 模式：不挂载生僻字索引，原候选与排序零变化
--   2. full 模式：按需挂载 models/tiger_rare.{idx,dat,pool}，可打出生僻字
--   3. 同码重码（如 gdk：吉 / 𠮷）：常用字仍居首位，生僻字排其后
--   4. 整句连打夹杂生僻字（如 ottqtq -> 是靐）正常参与解码
--   5. 切回 common 后立即恢复过滤

local repo = arg[1] or "."
package.path = repo .. "/lua/?.lua;" .. repo .. "/lua/?/init.lua;" .. package.path

rime_api = {
    get_user_data_dir = function() return repo end,
    get_shared_data_dir = function() return repo end,
}

local ts = require("tiger_sentence")
local chars = require("tiger_sentence_characters")

local checks = 0
local function check(cond, msg)
    checks = checks + 1
    if not cond then
        error("FAIL: " .. tostring(msg), 2)
    end
end

local function has_text(list, target)
    for i = 1, #list do
        if list[i].text == target then return i end
    end
    return nil
end

-- 1. common 模式：不出现大字集生僻字
chars.mode = "common"
do
    local path = os.tmpname()
    local function reload(text)
        local file = assert(io.open(path, "wb"))
        assert(file:write(text))
        assert(file:close())
        return chars.reload(path)
    end
    local built_in = require("tiger_sentence_common_data")
    local revision = chars.revision
    check(not reload(built_in) and not reload(built_in .. "\n"), "内置表的末尾换行不应触发重建")
    check(chars.revision == revision and chars.allows("吉") and not chars.allows("𠮷"), "常用字集加载不正确")
    check(reload("𠮷") and not chars.allows("吉") and chars.allows("𠮷"), "自定义字集未生效")
    check(not reload("\239\187\191\t𠮷　\r\n") and chars.revision == revision + 1, "BOM 和空白不改变字集")
    for _, bad in ipairs({"\128", "\192\175", "\230\137", "\237\160\128", "\244\144\128\128"}) do
        check(not reload("吉" .. bad) and chars.allows("𠮷") and not chars.allows("吉"), "非法 UTF-8 破坏字集")
    end
    check(reload(built_in .. "\n") and chars.revision == revision + 2, "切回默认表必须更新字集")
    check(chars.allows("吉") and not chars.allows("𠮷"), "切回常用字集过滤错误")
    os.remove(path)
end
chars.revision = chars.revision + 1
local common_tqtq = ts.decode("tqtq")
local common_gdk = ts.decode("gdk")
local common_wwww = ts.decode("wwww")
local common_esiu = ts.decode("esiu")
check(not has_text(common_tqtq, "靐"), "common 模式下 tqtq 不应出现靐")
check(common_gdk[1] and common_gdk[1].text == "吉", "common 模式下 gdk 首选应为吉")
check(not has_text(common_gdk, "𠮷"), "common 模式下 gdk 不应出现𠮷")
check(not has_text(common_wwww, "䲜"), "common 模式下 wwww 不应出现䲜")
check(not has_text(common_esiu, "𰻞"), "common 模式下 esiu 不应出现𰻞")

-- 2. full 模式：按需挂载生僻字分页索引
chars.mode = "full"
chars.revision = chars.revision + 1
local full_tqtq = ts.decode("tqtq")
local full_gdk = ts.decode("gdk")
local full_wwww = ts.decode("wwww")
local full_esiu = ts.decode("esiu")
local full_neih = ts.decode("neih")
check(has_text(full_tqtq, "靐") == 1, "full 模式下 tqtq 首选应为靐")
check(has_text(full_tqtq, "䨻") ~= nil, "full 模式下 tqtq 应包含䨻")
check(full_gdk[1] and full_gdk[1].text == "吉", "full 模式下 gdk 常用字首选吉不可被生僻字抢占")
check(has_text(full_gdk, "𠮷") ~= nil, "full 模式下 gdk 应包含生僻字𠮷")
check(has_text(full_wwww, "䲜") ~= nil, "full 模式下 wwww 应包含生僻字䲜")
check(has_text(full_esiu, "𰻞") ~= nil, "full 模式下 esiu 应包含生僻字𰻞")
check(has_text(full_neih, "怱") ~= nil, "full 模式下 neih 应包含基础表中的非常用字怱")

-- 3. 整句连打夹杂生僻字
local full_sent = ts.decode("ottqtq")
check(has_text(full_sent, "是靐") ~= nil, "full 模式下整句 ottqtq 应能组出「是靐」")

-- 4. full 模式下虎码+拼音双向混输不受全字集生僻字撞码影响
local mixed = require("tiger_mixed")
if not mixed.index_handle() then
    -- run_regressions 的隔离夹具不拷贝 7.5MB 的 pinyin.codes.*，提供最小索引夹具
    mixed.index = {
        lookup = function(code)
            if code == "jiyu" then
                return { { t = "觊觎" }, { t = "给予" }, { t = "基于" } }
            end
            return nil
        end,
    }
end
local plan = mixed.build_overlay("jiyubeuegmmup", "flypy")
check(plan ~= nil and plan.raw ~= nil, "full 模式下反查开头混输 build_overlay 不应返回 nil")
local rev_mixed = plan and ts.decode_with_overlay(plan.raw, plan.overlay, true, nil) or {}
check(has_text(rev_mixed, "觊觎她的美貌") ~= nil, "full 模式下反查开头混输应解出「觊觎她的美貌」")
local got_mixed = {}
yield = function(c) got_mixed[#got_mixed + 1] = c end
Candidate = function(t, s, e, text, comment) return { type = t, start = s, _end = e, text = text, comment = comment } end
mixed.translator.func("je`jiyubeuegmmup",
    { has_tag = function(_, t) return t == "mixed" end, start = 0, _end = 15 },
    { engine = { context = { get_option = function(_, name) return name == "yin_flypy" end } } })
check(has_text(got_mixed, "他觊觎她的美貌") ~= nil, "full 模式下虎码开头混输应解出「他觊觎她的美貌」")

-- 5. 切回 common 后立即恢复过滤
chars.mode = "common"
chars.revision = chars.revision + 1
local back_tqtq = ts.decode("tqtq")
local back_gdk = ts.decode("gdk")
check(not has_text(back_tqtq, "靐"), "切回 common 后 tqtq 不应再出现靐")
check(not has_text(back_gdk, "𠮷"), "切回 common 后 gdk 不应再出现𠮷")

print(string.format('{"status":"passed","full_charset_rare_checks":%d}', checks))
