package.path = "./lua/?.lua;" .. package.path
rime_api = {get_user_data_dir = function() return "." end}
local engine, inputs = assert(loadfile("tools/fivegram/cases.lua"))(arg[1])
assert(engine.model_status().loaded)
local function check(raw)
    if raw == "" then engine.reset_decode_cache() end
    local result = engine.decode(raw,false,"")
    io.write(raw)
    for _,v in ipairs(result) do
        io.write(("\t%q %.17g %.17g %.17g"):format(v.text,v.score,
            v.confidence_score,v.early_commit_confidence_score))
    end
    io.write("\n")
end
for _,raw in ipairs(inputs) do
    check("")
    for i=1,#raw do check(raw:sub(1,i)) end
end
for _,raw in ipairs(inputs) do
    check("")
    check(raw)
    for i=1,3 do check(raw:sub(1,-1-i)) end
    check(raw)
    local mid=#raw//2
    check(raw:sub(1,mid).."x"..raw:sub(mid+2))
    check(raw)
end
for _,raw in ipairs({"a","a;","a'","aa0","aa12","aa","nihao","fancha","zhongguo","woyao",""}) do check(raw) end
if arg[1]=="tiger" then
    for _,raw in ipairs({"zhhmn","zhhxhfgj","xhfgj","ot;","ot'","ot2","ot0","ot12"}) do check(raw) end
else
    for _,raw in ipairs({"desh","shi;","shi'","shi2","shi0","shi12","nihao","beijing"}) do check(raw) end
end
