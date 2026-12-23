-- 虎整句统一辅助注释滤镜（合并 chaifen / charset_comment_filter / unicode_display）
-- 目标：
--   1. 所有辅助注释开关全关且非反查拆字场景时，tags_match 直接返回 false，
--      C++ 层直接跳过，零 LuaTranslation 分配与 GC 触发；
--   2. 开启任意一个或多个辅助注释开关时，单次遍历候选完成所有注释拼接，
--      避免 3 层 Lua 滤镜串行透传。
--
-- 2026-12-20 修复（反查无字根）：
--   librime 在 TranslateSegments 里调用 AppliesToSegment(segment)→tags_match(seg, env)。
--   旧实现只认 context.composition:back() 的 tag，一旦此刻 composition 还取不到
--   （或 back 不是当前段），判定失败 → 整个 filter 被跳过 → 反查（tag=yin_flypy 等，
--   yin_pick.lua 换过）永远没有字根注释。现在直接用传入的当前段 seg 判定、
--   并把它交给 ZH.init；反查段一律放行，最终判定在 M.func 再做一次。

local chaifen = require("chaifen")
local charset_comment = require("charset_comment_filter")
local unicode_display = require("unicode_display")

local M = {}

local YIN_TAGS = { "yin_add_user", "yin_flypy", "yin_qp", "yin_zrm", "yin_mspy", "yin_sogou" }

local function seg_has_yin(seg)
    if not seg then return false end
    for _, t in ipairs(YIN_TAGS) do
        if seg:has_tag(t) then return true end
    end
    return false
end

local function should_enable_chaifen(env, seg)
    chaifen.ZH.init(env, seg)
    return env.chaifen_enabled == true
end

function M.init(env)
    chaifen.CF.init(env)
end

-- librime-lua 会在创建 LuaTranslation 前先调用 tags_match；
-- 返回 false 时直接跳过整个 Lua 滤镜，避免无谓的协程/对象创建与 GC。
function M.tags_match(seg, env)
    local ctx = env.engine.context
    -- 无论由哪个辅助开关放行，均记录当前段供 M.func 在 composition 未就绪时兜底
    env._cf_seg = seg
    if ctx:get_option("charset_comment_filter") then
        return true
    end
    if ctx:get_option("udpf_switch") and #(ctx.input or "") >= 1 then
        return true
    end
    if should_enable_chaifen(env, seg) then
        return true
    end
    -- 反查段无条件放行（最终在 M.func 里判定），不让 tags_match 的时序问题把整段注释关掉
    if seg_has_yin(seg) then
        return true
    end
    return false
end

function M.func(input, env)
    local ctx = env.engine.context
    chaifen.CF.init(env)

    local seg = nil
    pcall(function() seg = ctx.composition:back() end)
    if not seg then seg = env._cf_seg end
    env._cf_seg = nil
    local do_chaifen = should_enable_chaifen(env, seg)
    local do_u_block = ctx:get_option("charset_comment_filter") == true
    local do_u_code = ctx:get_option("udpf_switch") == true and #(ctx.input or "") >= 1

    if not do_chaifen and not do_u_block and not do_u_code then
        for cand in input:iter() do
            yield(cand)
        end
        return
    end

    for cand in input:iter() do
        if do_chaifen then
            local cf_comment = chaifen.CF.run(cand, env)
            if cf_comment then
                local g = cand:get_genuine()
                local existing = g.comment
                if existing and existing ~= "" then
                    g.comment = existing .. " " .. cf_comment
                else
                    g.comment = cf_comment
                end
            end
        end
        if do_u_block then
            charset_comment.annotate(cand)
        end
        if do_u_code then
            unicode_display.annotate(cand)
        end
        yield(cand)
    end
end

return M
