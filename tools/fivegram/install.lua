-- Patch only the in-memory benchmark chunk, including the isolated pinyin instance.
local path = assert(package.searchpath("tiger_sentence", package.path))
local file = assert(io.open(path))
local source = file:read("*a")
file:close()
local function replace(old,new)
    local i,j = assert(source:find(old,1,true))
    assert(not source:find(old,j+1,true))
    source = source:sub(1,i-1)..new..source:sub(j+1)
end
replace("local function dedup_limit(bucket, limit)",[[
ranking_prior.native = dofile((arg[4]=="state" or arg[4]=="unified") and "tools/fivegram/state.lua" or "tools/fivegram/beam.lua")
local function dedup_limit(bucket, limit)
    if bucket and bucket.groups then
        return ranking_prior.native.finish(bucket,limit,ensure_kn(),active_allow_duplicate_single,
            has_supplements and supplement_matcher.nodes or {},emitted_character_reward)
    end]])
local loop = "for c = 1, #current do\n                                    local item = current[c]"
replace(loop,[[
if not correction.searching and not learning_index then
    local bucket = states[consumed_end]
    bucket.boundary = consumed_end
    ranking_prior.native.queue(bucket,current,selected_candidates,whole_input_edge,
        selected_rank,code_length,rank_penalty,whole_input_single_character_reward,
        code_reward_per_key,protect_primary_rare,candidate_chars)
else
]]..loop)
replace("end -- whole-edge budget reservation","end -- whole-edge budget reservation\n end")
local function instance()
    return assert(load(source, "@"..path))()
end
package.preload.tiger_sentence = instance
local original = dofile
function dofile(name)
    if name == path then return instance() end
    return original(name)
end
-- Preserve the original evaluator for correction and other non-native paths.
local first = assert(source:find("local function evaluate_state(item)",1,true))
local last = assert(source:find("-- Partial tails",first,true))
local original_eval = source:sub(first,last-1)
local body = original_eval:sub((assert(original_eval:find("    return {",1,true))))
body = body:gsub("item.score %+ ending_adjustment","score")
           :gsub("confidence_score %+ personalization","early")
replace(original_eval,original_eval:gsub("local function evaluate_state","function ranking_prior.lua_evaluate_state")..[[
local function evaluate_state(item)
    if not item.native_path then return ranking_prior.lua_evaluate_state(item) end
    local score, confidence_score, early = ensure_kn().evaluate(item,
        path_isolation_penalty(item), isolation_penalty(item.text),
        ranking_prior.supplement_early_commit_cap, ranking_prior.supplement_early_commit_scale,
        ranking_prior.personalized_early_commit_cap)
]]..body)

if arg[4]=="codes" or arg[4]=="state" or arg[4]=="unified" then
    package.loaded.tiger_codes = assert(package.loadlib(arg[1],"luaopen_tiger_codes"))()
    -- Use the original loader and its three strings; replace only both accessors.
    local index = assert(package.searchpath("tiger_sentence_pinyin_index",package.path))
    local f = assert(io.open(index))
    local src = f:read("*a")
    f:close()
    local a = assert(src:find("  local function entries_at",1,true))
    local b = assert(src:find("  return {\n    path = index_path",a,true))
    package.preload.tiger_sentence_pinyin_index = assert(load(src:sub(1,a-1) ..
        '  local lookup,has_prefix = require("tiger_codes").open(index,data,pool)\n' ..
        src:sub(b),"@"..index))
    local start = assert(source:find("local function expand_range",1,true))
    local first_loop = assert(source:find("        if #current > 0 then",start,true))
    local next_fn = assert(source:find("local function segmented_from_path",first_loop,true))
    local original_loop = source:sub(first_loop,next_fn-1)
    source = source:sub(1,first_loop-1)..[[
        if #current>0 and not correction.searching and not learning_index then
            local edges = require("tiger_codes").scan(lexicon_state,raw,position,
                minimum_consumed_end,active_allow_duplicate_single)
            for _,list in ipairs(edges) do
                local bucket = states[list.boundary]
                bucket.boundary = list.boundary
                if current._truncated then bucket._truncated = true end
                ranking_prior.native.queue(bucket,current,list,position==0 and list.boundary==length,
                    list.rank,list.length,rank_penalty,whole_input_single_character_reward,
                    code_reward_per_key,protect_primary_rare,candidate_chars)
            end
]]..original_loop:gsub("        if #current > 0 then","        elseif #current > 0 then",1)..source:sub(next_fn)
    replace("lexicon_state.codes = index.codes", [[lexicon_state.codes = index.codes
    if characters.mode ~= "full" and user_word_count == 0 and not data_file_override then
        lexicon_state.native_index,lexicon_state.native_lists = require("tiger_codes").build(index.codes)
    else
        lexicon_state.native_index,lexicon_state.native_lists = nil,nil
    end]])
    replace("lexicon_state.codes = codes\n        lexicon_state.lengths = override.lengths", [[
        lexicon_state.native_index,lexicon_state.native_lists = nil,nil
        lexicon_state.codes = codes
        lexicon_state.lengths = override.lengths]])
end

if arg[4]=="unified" then
    replace("local function decode(raw_code, include_early_commit, required_text_prefix, locked)",[[
ranking_prior.unified = dofile("tools/fivegram/unified.lua")
local function decode(raw_code, include_early_commit, required_text_prefix, locked)]])
    replace("    local old_states = decode_cache.states\n    if old_states and old_raw == raw and", [[
    local old_states = decode_cache.states
    if not correction.enabled and not learning_index and lexicon_state.allow_short_key==nil
        and not lexicon_state.allow_short_positions
        and (lexicon_state.user_words or 0)==0 and ensure_kn() and ensure_kn().decode then
        states=ranking_prior.unified(decode_cache,ensure_kn(),raw,lexicon_state,
            has_supplements and supplement_matcher.nodes or {},{
                duplicate=active_allow_duplicate_single,penalty=rank_penalty,
                bonus=whole_input_single_character_reward,code=ranking_prior.canonical_code_reward,
                reward=emitted_character_reward,full=long_input_full_beam_length,width=beam_width,
                narrow=long_input_beam_width,threshold=isolation_threshold,lambda=isolation_lambda,
                min_length=ranking_prior.canonical_isolation_min_code_length,
                factor=ranking_prior.canonical_isolation_factor,cap=ranking_prior.supplement_early_commit_cap,
                scale=ranking_prior.supplement_early_commit_scale,personal=ranking_prior.personalized_early_commit_cap})
    elseif old_states and old_raw == raw and]])
    replace("    local score, confidence_score, early = ensure_kn().evaluate(item,",[[
    local score,confidence_score,early=item.final_score,item.confidence,item.early
    if not score then score, confidence_score, early = ensure_kn().evaluate(item,]])
    replace("        ranking_prior.personalized_early_commit_cap)\n"..body,
        "        ranking_prior.personalized_early_commit_cap) end\n"..body)
    replace("reset_decode_cache = function()\n", "reset_decode_cache = function()\n    decode_cache.native=nil\n")
    replace('    if raw == "" or not has_letter(raw) then\n        decode_cache.raw',
        '    if raw == "" or not has_letter(raw) then\n        decode_cache.native=nil\n        decode_cache.raw')
end
