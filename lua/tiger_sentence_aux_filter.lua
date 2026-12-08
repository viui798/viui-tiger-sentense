-- 虎整句统一辅助注释滤镜（合并 chaifen / charset_comment_filter / unicode_display）
-- 目标：
--   1. 所有辅助注释开关全关且非反查拆字场景时，tags_match 直接返回 false，
--      C++ 层直接跳过，零 LuaTranslation 分配与 GC 触发；
--   2. 开启任意一个或多个辅助注释开关时，单次遍历候选完成所有注释拼接，
--      避免 3 层 Lua 滤镜串行透传。

local chaifen = require("chaifen")
local charset_comment = require("charset_comment_filter")
local unicode_display = require("unicode_display")

local M = {}

local function should_enable_chaifen(env)
    chaifen.ZH.init(env)
    return env.chaifen_enabled == true
end

function M.init(env)
    chaifen.CF.init(env)
end

-- librime-lua 会在创建 LuaTranslation 前先调用 tags_match；
-- 返回 false 时直接跳过整个 Lua 滤镜，避免无谓的协程/对象创建与 GC。
function M.tags_match(seg, env)
    local ctx = env.engine.context
    if ctx:get_option("charset_comment_filter") then
        return true
    end
    if ctx:get_option("udpf_switch") and #(ctx.input or "") >= 1 then
        return true
    end
    if should_enable_chaifen(env) then
        return true
    end
    return false
end

function M.func(input, env)
    local ctx = env.engine.context
    chaifen.CF.init(env)

    local do_chaifen = should_enable_chaifen(env)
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
                cand:get_genuine().comment = cf_comment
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
