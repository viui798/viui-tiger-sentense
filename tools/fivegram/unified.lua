-- One search call for a complete input. Read the resulting levels lazily.
local meta = {
    __len=function(t) return t.count end,
    __index=function(t,i)
        if math.type(i)~="integer" or i<1 or i>t.count then return end
        local p,pos,j=t.read(t.cache,t.boundary,i,t.generation)
        local parent=t.states[pos][j]
        p.previous=parent
        p.prev2=p.prev2 or parent.prev1
        p.raw_length=t.boundary
        rawset(t,i,p)
        return p
    end
}
return function(cache,model,raw,lex,nodes,config)
    cache.native=cache.native or model.new_cache()
    local counts,generation,keep=model.decode(lex,raw,cache.native,nodes,config)
    if decode_stats then decode_stats(raw,keep) end
    local states=keep>0 and cache.states or {}
    states[0]={{text="",prev1="\2",prev2="\2",raw_length=0,score=0,mass_score=0,
        max_rank=1,code_score=0,supplement_score=0,lm1=model.bos_id,lm2=0,lm3=0,lm4=0,lm_count=1}}
    for i=#states,#counts+1,-1 do states[i]=nil end
    for i,n in ipairs(counts) do
        if i<=keep and i<#counts and states[i] then
            states[i].generation=generation
        else
            states[i]=setmetatable({_frozen=true,_truncated=n<0,count=n<0 and -n-1 or n,
            states=states,read=model.cached_path,cache=cache.native,generation=generation,boundary=i},meta)
        end
    end
    return states
end
