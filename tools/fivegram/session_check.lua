-- Loaded only in the disposable host after throughput measurements.
local native = assert(tiger_session)
local function prefix(s, share, base)
    return {text=s,raw_length=4,share=share,base_share=base,boundary_closed=true}
end
local function step(trackers, prefixes, neutral, truncated)
    return native.advance(trackers,prefixes,0,"",nil,truncated,false,neutral,
        function() return true end,{})
end
local p = prefix("虎码",1,.999)
local t = step({}, {p})
local key = "虎码\0314"
assert(t[key].strong_count==1)
t = step(t,{p})
assert(t[key].strong_count==2)
local weak = prefix("虎码",.98,.98)
for i=1,3 do
    t = step(t,{weak},true)
    assert(t[key].strong_count==0 and t[key].evidence_count==0 and t[key].gap_count==i)
end
assert(not next(step(t,{weak},true)))
assert(not next(step(t,{prefix("虎码",1,.998)},false,true)))
assert(not next(step(step({},{p}),{weak,prefix("虎猫",.989,.989)},true)))
io.stderr:write("gap checks passed\n")
