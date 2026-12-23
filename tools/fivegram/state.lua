-- The Lua cache retains parent buckets. Materialize only paths actually read
-- by lexical priors, evidence collection or other Lua consumers.
local api = require("tiger_codes")
local M = {}
function M.queue(bucket,current,candidates,direct,selected,length,penalty,bonus,reward,protect)
    if #candidates==0 then return end
    if not bucket.groups then
        bucket.groups=api.batch()
        bucket.parents={}
    end
    api.enqueue(bucket.groups,candidates,direct,selected,length,penalty,bonus,reward,protect)
    bucket.parents[#bucket.parents+1]=current
end
local meta = {
    __len=function(t) return t.count end,
    __index=function(t,i)
        if math.type(i)~="integer" or i<1 or i>t.count then return nil end
        local p,g,j=api.path(t._batch,i)
        local parent=t.parents[g][j]
        p.previous=parent
        p.prev2=p.prev2 or parent.prev1
        p.raw_length=t.boundary
        rawset(t,i,p)
        return p
    end
}
function M.finish(bucket,limit,model,score_first,nodes,reward)
    local n,truncated=model.beam(bucket.groups,limit,score_first,nodes,reward,bucket.parents)
    return setmetatable({_batch=bucket.groups,parents=bucket.parents,count=n,
        boundary=bucket.boundary,_frozen=true,_truncated=truncated or bucket._truncated or false},meta)
end
return M
