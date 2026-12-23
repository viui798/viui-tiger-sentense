-- Inserted only in the disposable main instance. Reuse the original store's
-- validation, undo handling, active configuration and per-code demotions.
function M.claw_snapshot(env, version)
    local ctx = env.engine.context
    characters.activate(ctx)
    ensure_lexicon(env)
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
        rows[#rows+1] = table.concat(fields, "\t") .. "\t"
    end
    for _, entry in ipairs(zaoci_bridge.entries() or {}) do
        row(supplement.demoted(entry.code, entry.word) and "D" or "W", entry.code, entry.word)
    end
    for _, e in ipairs(live.store and live.store.events or {}) do
        if e.mode == live.mode then row(e.levels, e.code, e.text, e.context or "") end
    end
    ctx:set_property("_claw_data", table.concat(rows, "\n"))
    ctx:set_property("_claw_revision", tostring((tonumber(ctx:get_property("_claw_revision")) or 0)+1))
    env._claw_index, env._claw_version, env._claw_mode = index, version, live.mode
    return true
end
