-- 虎整句辅助处理器分发器（将 7 个轻量辅助 lua_processor 合并为 pre / post 两个入口）
-- 目标：
--   · 保持与原串行链 100% 一致的调用顺序、返回值短路与 notifier 生命周期；
--   · 每敲一个键减少 5 次 C++ <-> Lua FFI 往返；
--   · 每个子处理器使用独立 sub_env（__index = env）避免 env 字段冲突。

local input_statistics_proc = require("input_statistics_proc")
local set_schema = require("set_schema")
local tiger_zaoci = require("tiger_zaoci")
local key_counter = require("key_counter")
local yin_full = require("yin_full")
local reverse_freq = require("reverse_freq")
local tiger_kf = require("tiger_kf")

local K_NOOP = 2

local function make_sub_env(env)
    return setmetatable({}, { __index = env })
end

local function make_chain(entries)
    local M = {}

    function M.init(env)
        local sub_envs = {}
        for i, entry in ipairs(entries) do
            local se = make_sub_env(env)
            sub_envs[i] = se
            if entry.init then
                entry.init(se)
            end
        end
        env._dispatch_sub_envs = sub_envs
    end

    function M.fini(env)
        local sub_envs = env._dispatch_sub_envs
        if not sub_envs then
            return
        end
        for i = #entries, 1, -1 do
            local entry = entries[i]
            if entry.fini and sub_envs[i] then
                entry.fini(sub_envs[i])
            end
        end
        env._dispatch_sub_envs = nil
    end

    function M.func(key, env)
        local sub_envs = env._dispatch_sub_envs
        if not sub_envs then
            M.init(env)
            sub_envs = env._dispatch_sub_envs
        end
        for i = 1, #entries do
            local fn = entries[i].func
            if fn then
                local res = fn(key, sub_envs[i])
                if res ~= nil and res ~= K_NOOP then
                    return res
                end
            end
        end
        return K_NOOP
    end

    return M
end

local function wrap(mod)
    if type(mod) == "function" then
        return { func = mod }
    end
    return {
        init = mod.init,
        func = mod.func or mod.processor,
        fini = mod.fini,
    }
end

-- recognizer 之前的 5 个辅助处理器（严格保持原顺序）
local pre = make_chain({
    wrap(input_statistics_proc),
    wrap(set_schema),
    wrap(tiger_zaoci.processor),
    wrap(key_counter),
    wrap(yin_full),
})

-- recognizer 之后的 2 个辅助处理器（reverse_freq 仅在 init/fini 挂/断 notifier，不拦截按键）
local post = make_chain({
    {
        init = reverse_freq.init,
        func = nil,
        fini = reverse_freq.fini,
    },
    wrap(tiger_kf),
})

return {
    pre = pre,
    post = post,
}
