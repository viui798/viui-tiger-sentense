"""Build an isolated experimental schema from the working tree."""
from pathlib import Path
import shutil
import sys

automatic = "--auto" in sys.argv
if automatic:
    sys.argv.remove("--auto")
root = Path(__file__).resolve().parents[2]
dest = Path(sys.argv[1]).resolve()
dest.mkdir()  # never patch an existing profile
for pattern in ("*.yaml", "tiger_sentence.*.txt", "rime.lua"):
    for src in root.glob(pattern):
        if src.name != "squirrel.custom.yaml":
            shutil.copyfile(src, dest / src.name)
for name in ("lua", "opencc", "dicts", "tiger_dicts", "models"):
    shutil.copytree(root / name, dest / name)

def patch(name, old, new):
    path = dest / name
    data = path.read_text()
    if data.count(old) != 1:
        raise ValueError(name)
    path.write_text(data.replace(old, new))

patch("tiger_sentence.schema.yaml", "  - name: ascii_mode",
      "  - name: tiger_native\n" + ("    reset: 1\n" if automatic else "") + "    states: [ Lua 整句, 原生整句 ]\n  - name: ascii_mode")
entry = "    - lua_translator@tiger_sentence_dispatch"
patch("tiger_sentence.schema.yaml", entry, "    - tiger_native_translator\n" + entry)
main = "    - lua_processor@tiger_sentence_processor"
patch("tiger_sentence.schema.yaml", main, "    - tiger_native_processor\n" + main)
# The optional Lua C module must match the host Lua ABI.
if len(sys.argv) > 2:
    module = Path(sys.argv[2]).resolve(strict=True)
    import json
    patch("rime.lua", 'local tiger_sentence = require("tiger_sentence")',
          f'''if _VERSION == "Lua 5.4" and package.loadlib then
    local loader = package.loadlib({json.dumps(str(module), ensure_ascii=False)}, "luaopen_tiger_early")
    if loader then
        local ok, select_prefix = pcall(loader)
        if ok and type(select_prefix) == "table" then
            tiger_session = select_prefix
            tiger_native_select_prefix = select_prefix.select
        end
    end
end
local tiger_sentence = require("tiger_sentence")''')
    patch("lua/tiger_sentence.lua", "    for _, tracker in pairs(state.trackers) do",
          '''    if tiger_native_select_prefix and env.engine.context:get_option("tiger_native") then
        selected = tiger_native_select_prefix(state.trackers, evidence_raw, #state.committed_raw,
            state.committed_text, visible_top, retain, state.last_auto_commit_raw_length,
            lexicon_state.codes, lexicon_state.max_code_len)
    else
    for _, tracker in pairs(state.trackers) do''')
    patch("lua/tiger_sentence.lua", "    if not selected or\n        #evidence_raw",
          "    end\n    if not selected or\n        #evidence_raw")

patch("lua/tiger_sentence.lua", "local M = {}", "local M = {}\n" +
      Path(__file__).with_name("claw_snapshot.lua").read_text())
patch("rime.lua", 'local tiger_sentence = require("tiger_sentence")',
      'local tiger_sentence = require("tiger_sentence")\ntiger_claw_snapshot = tiger_sentence.claw_snapshot')

# The standalone translator has no personalization. Route such sessions
# through the shared learning journal and the native extension instead.
patch("lua/tiger_sentence_proc_dispatch.lua", "        local sub_envs = env._dispatch_sub_envs\n        if not sub_envs then\n            M.init(env)", """        local ctx = env.engine.context
        if ctx:get_option("tiger_native") and not ctx:is_composing() then
            if env._user_version ~= tiger_zaoci.store_version() then
                env._user_count = #tiger_zaoci.lexicon_entries()
                env._user_version = tiger_zaoci.store_version()
            end
            local personal = env._user_count > 0
            if not personal then
                local file = io.open(rime_api.get_user_data_dir().."/自学习-tiger_sentence.txt", "rb")
                if file then personal = file:seek("end") > 0; file:close() end
            end
            local value = personal and "1" or ""
            if ctx:get_property("_claw_enabled") == "1" then
                if personal then
                    local ok, valid = pcall(tiger_claw_snapshot, env, env._user_version)
                    if ok and valid then value = "" end
                elseif ctx:get_property("_claw_revision") ~= "" then
                    ctx:set_property("_claw_data", "")
                    ctx:set_property("_claw_revision", "")
                end
            end
            if ctx:get_property("_tiger_personal") ~= value then ctx:set_property("_tiger_personal",value) end
        end
        local sub_envs = env._dispatch_sub_envs
        if not sub_envs then
            M.init(env)""")

if len(sys.argv) > 2:
    main = "lua/tiger_sentence.lua"
    shutil.copyfile(Path(__file__).with_name("unified.lua"), dest / "lua/tiger_unified.lua")
    patch(main, "local function processor(key_event, env)", """local function processor(key_event, env)
    local native = env.engine.context:get_option("tiger_native") and tiger_session or nil
    if lexicon_state.session ~= native then
        lexicon_state.session = native
        reset_decode_cache()
        kn_model = false
    end""")
    patch(main, "    kn_model, kn_load_error = kn_reader.try_load(memory_profiles[active_memory_profile])",
          """    if lexicon_state.session then
        local ok, m = pcall(lexicon_state.session.open, kn_reader.candidate_paths()[1])
        if ok then
            m.path, m.format = kn_reader.candidate_paths()[1], "TCSKNM03"
            function m.logp(x,y,t)
                local a,b,c,d,n = m.bos_id,0,0,0,1
                local score
                if x~=BOS then score,a,b,c,d,n=m.step(a,b,c,d,n,x) end
                if x~=BOS or y~=BOS then score,a,b,c,d,n=m.step(a,b,c,d,n,y) end
                return m.step(a,b,c,d,n,t)
            end
            kn_model=m
            return m
        end
    end
    kn_model, kn_load_error = kn_reader.try_load(memory_profiles[active_memory_profile])""")
    patch(main, "    local qualifying = {}", """    if lexicon_state.session then
        state.trackers = lexicon_state.session.advance(state.trackers,prefixes,
            #state.committed_raw,state.committed_text,visible_top,truncated,
            merged_incomplete_tail,early_commit_evidence.neutral_low_confidence,
            prefix_belongs_to_visible,decoded)
        save_transient_state(context,state,env)
        try_commit_mature_prefix(env,state,evidence_raw,visible_top)
        return
    end
    local qualifying = {}""")
    patch(main, "    if user_entries and #user_entries > 0 then", """    if lexicon_state.session and user_entries and #user_entries > 0 then
        entries,user_word_count = lexicon_state.session.merge(entries,user_entries,whitelist)
    elseif user_entries and #user_entries > 0 then""")
    for args in ("raw, text, consumed_end, item", "raw, item.text, r, seed"):
        call = "learning_index, learning_mode, " + args
        patch(main, call + ")", call + ", lexicon_state.session)")
    patch("lua/tiger_sentence_learning.lua", "function M.reward(index, mode, raw, text, finish, previous)",
          """function M.reward(index, mode, raw, text, finish, previous, native)
    if native and index and #index.codes > 0 and mode ~= "" then
        return native.reward(index,mode,raw,text,finish,previous,M,path_context)
    end""")
    patch(main, "reset_decode_cache = function()\n", "reset_decode_cache = function()\n    decode_cache.native=nil\n")
    patch(main, "    local old_states = decode_cache.states\n    if old_states and old_raw == raw and",
          """    local old_states = decode_cache.states
    local use_native = lexicon_state.session and not correction.enabled and
        (not learning_index or #learning_index.codes==0) and lexicon_state.allow_short_key==nil
        and not lexicon_state.allow_short_positions and lexicon_state.user_words==0
        and ensure_kn() and ensure_kn().decode
    if not use_native and decode_cache.native then
        decode_cache.native=nil
        old_states=nil
    end
    if use_native and (not old_states or old_raw~=raw or not decode_cache.native) then
        states=require("tiger_unified")(decode_cache,ensure_kn(),raw,lexicon_state,
            has_supplements and supplement_matcher.nodes or {},{
                duplicate=active_allow_duplicate_single,penalty=rank_penalty,
                bonus=whole_input_single_character_reward,code=ranking_prior.canonical_code_reward,
                reward=emitted_character_reward,full=long_input_full_beam_length,width=beam_width,
                narrow=long_input_beam_width,threshold=isolation_threshold,lambda=isolation_lambda,
                min_length=ranking_prior.canonical_isolation_min_code_length,
                factor=ranking_prior.canonical_isolation_factor,cap=ranking_prior.supplement_early_commit_cap,
                scale=ranking_prior.supplement_early_commit_scale,personal=ranking_prior.personalized_early_commit_cap})
    elseif old_states and old_raw == raw and""")
    patch(main, '    if raw == "" or not has_letter(raw) then\n        decode_cache.raw',
          '    if raw == "" or not has_letter(raw) then\n        decode_cache.native=nil\n        decode_cache.raw')
    patch("lua/tiger_unified.lua", "    if decode_stats then", r'''    if os.getenv("TIGER_TIMING") then io.stderr:write("beam keep ",keep,"\n") end
    if decode_stats then''')
    # Reuse final native scores, preserving the original candidate fields.
    source = (dest / main).read_text()
    start = source.index("local function evaluate_state(item)")
    end = source.index("-- Partial tails", start)
    block = source[start:end]
    result = block[block.index("    return {"):]
    result = result.replace("item.score + ending_adjustment", "item.final_score")
    result = result.replace("confidence_score = confidence_score,", "confidence_score = item.confidence,")
    result = result.replace("confidence_score + personalization", "item.early")
    patch(main, block, block.replace("local function evaluate_state(item)",
          "local function evaluate_state(item)\n    if item.native_path and item.final_score then\n" +
          result + "\n"))
    patch(main, "local function build_prefix_evidence(pool)", """local function build_prefix_evidence(pool)
    if lexicon_state.session then
        return lexicon_state.session.evidence(pool)
    end""")
