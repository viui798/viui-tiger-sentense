-- 在仓库根运行。只在本进程拦截 step，记录真实拼音解码查询。
package.path = "./lua/?.lua;" .. package.path
rime_api = {get_user_data_dir = function() return "." end}
local reader = require("tiger_sentence_fivegram")
local load = reader.load
local queries = {}
reader.load = function(...)
    local m = load(...)
    local step = m.step
    m.step = function(a,b,c,d,n,t)
        if #queries < 100000 then
            queries[#queries+1] = {a,b,c,d,n,t}
        end
        return step(a,b,c,d,n,t)
    end
    return m
end
local engine, inputs = assert(loadfile("tools/fivegram/cases.lua"))(arg[2])
for _,raw in ipairs(inputs) do
    for i=1,#raw do
        engine.decode_full(raw:sub(1,i), false, "")
        if #queries >= 100000 then break end
    end
    if #queries >= 100000 then break end
end
assert(#queries > 0)
reader.load = load
collectgarbage()
local start = os.clock()
local m = load("models/sentence-fivegram-mobile.bin")
print("Lua", #queries, "load_ms", (os.clock()-start)*1000)
local scores, ids = {}, {}
for i=1,#queries do scores[i],ids[i]=0,0 end
for pass=1,8 do
    start = os.clock()
    for i,q in ipairs(queries) do
        scores[i],ids[i] = m.step(q[1],q[2],q[3],q[4],q[5],q[6])
    end
    print(pass,(os.clock()-start)*1000)
end
local out = assert(io.open(assert(arg[1]),"wb"))
for i,q in ipairs(queries) do
    out:write(("%d %d %d %d %d %s %.17g %d\n"):format(q[1] or 0,q[2] or 0,
        q[3] or 0,q[4] or 0,q[5],q[6],scores[i],ids[i]))
end
out:close()
m.close()
