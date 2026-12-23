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

local function sync_native_personal(env)
    local ctx = env.engine.context
    if not ctx:get_option("tiger_native") or ctx:is_composing() then
        return
    end
    local store_ver = tiger_zaoci.store_version()
    if env._user_version ~= store_ver then
        env._user_count = #tiger_zaoci.lexicon_entries()
        env._user_version = store_ver
    end
    local personal = (env._user_count or 0) > 0
    if not personal and rime_api and rime_api.get_user_data_dir then
        local file = io.open(rime_api.get_user_data_dir() .. "/自学习-tiger_sentence.txt", "rb")
        if file then
            personal = (file:seek("end") or 0) > 0
            file:close()
        end
    end
    local value = personal and "1" or ""
    if ctx:get_property("_claw_enabled") == "1" then
        if (personal or env._feedback) and type(tiger_claw_snapshot) == "function" then
            local ok, valid = pcall(tiger_claw_snapshot, env, env._user_version)
            if ok and valid then
                value = ""
            elseif env._feedback then
                value = "1"
            end
        elseif not personal and ctx:get_property("_claw_revision") ~= "" then
            ctx:set_property("_claw_data", "")
            ctx:set_property("_claw_revision", "")
        end
    end
    if ctx:get_property("_tiger_personal") ~= value then
        ctx:set_property("_tiger_personal", value)
    end
end

local function make_chain(entries, before_hook)
    local M = {}

    function M.init(env)
        local ctx = env.engine.context
        if before_hook and tiger_native_personal and ctx.property_update_notifier and
            not require("tiger_sentence_features").first_choice_selection then
            env._feedback = ctx.property_update_notifier:connect(function(context, name)
                if name ~= "_claw_feedback" then return end
                local live = env._tiger_learning
                if not live or not live.store or live.mode == "" then return end
                local events = {}
                for mode, code, text, prefix, levels in context:get_property(name):gmatch(
                    "([^\t\n]+)\t([^\t\n]+)\t([^\t\n]+)\t([^\t\n]*)\t(%d+)\n") do
                    if mode == live.mode then
                        events[#events + 1] = {mode=mode, code=code, text=text, context=prefix,
                            levels=tonumber(levels), time=os.time()}
                    end
                end
                if #events > 0 then require("tiger_sentence_learning").confirm(live.store, events) end
            end)
            ctx:set_property("_claw_feedback_ready", "1")
        end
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
        if env._feedback then
            env._feedback:disconnect()
            env.engine.context:set_property("_claw_feedback_ready", "")
            env._feedback = nil
        end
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
        if before_hook then
            before_hook(env)
        end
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
}, sync_native_personal)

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
