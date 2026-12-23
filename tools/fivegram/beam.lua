-- Experimental normal, unlearned search. Lua retains the lattice and final priors.
local M = {}
function M.queue(bucket, current, candidates, direct, selected, length, penalty, bonus, code_reward, protect, chars)
    if #candidates == 0 then return end
    assert(not bucket._best and #bucket == 0)
    local groups = bucket.groups or {}
    bucket.groups = groups
    local edges = {}
    for k,c in ipairs(candidates) do
        assert(not c.user, "user dictionary not enabled in benchmark")
        local list = chars(c)
        edges[k] = {text=c.t, rank=c.r, chars=list,
            penalty=selected==0 and penalty*math.log(c.r) or 0,
            bonus=direct and selected==0 and c.whole_single_reward_eligible and #list==1 and bonus or 0,
            code=selected==0 and c.primary_single and #list==1 and code_reward*length or 0,
            primary=protect and #list==1 and (c.primary_single or selected>0),
            length=protect and length or nil}
    end
    groups[#groups+1] = {current=current, edges=edges, direct=direct and 1 or 0}
end
function M.finish(bucket,limit,model,score_first,nodes,reward)
    local result,truncated = model.beam(bucket.groups,limit,score_first,nodes,reward)
    for _,p in ipairs(result) do
        local parent,e = p.previous,p.edge
        p.edge=nil
        p.native_path=true
        p.edge_chars=e.chars
        p.edge_primary_single=e.primary
        p.edge_code_length=e.length
        p.prev1=e.chars[#e.chars]
        p.prev2=e.chars[#e.chars-1] or parent.prev1
        p.supplement_score=p.supplement_score+parent.supplement_score
        p.code_score=parent.code_score+e.code
        p.text_length=#p.text
        p.text_char_count=parent.text_char_count+#e.chars
        p.raw_length=bucket.boundary
        p.learning_score,p.learning_potential,p.learning_early_commit_bonus=0,0,0
    end
    result._frozen=true
    result._truncated=truncated or bucket._truncated or false
    return result
end
return M
