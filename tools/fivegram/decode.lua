package.path = "./lua/?.lua;" .. package.path
rime_api = {get_user_data_dir = function() return "." end}
if arg[1] ~= "lua" then
    local native = assert(package.loadlib(arg[1], "luaopen_tiger_native"))()
    require("tiger_sentence_fivegram").load = function(path)
        local m = native(path)
        m.path, m.format = path, "TCSKNM03"
        function m.logp(x,y,t)
            local a,b,c,d,n = m.bos_id,0,0,0,1
            local score
            if x~="\2" then score,a,b,c,d,n=m.step(a,b,c,d,n,x) end
            if x~="\2" or y~="\2" then score,a,b,c,d,n=m.step(a,b,c,d,n,y) end
            return m.step(a,b,c,d,n,t)
        end
        return m
    end
end
if arg[4]=="beam" or arg[4]=="codes" or (arg[4]=="state" or arg[4]=="unified") then dofile("tools/fivegram/install.lua") end
local engine, inputs = assert(loadfile("tools/fivegram/cases.lua"))(arg[2])
assert(engine.model_status().loaded)
local out = assert(io.open(arg[3],"w"))
if arg[5]=="edits" then return dofile("tools/fivegram/edits.lua")(engine,inputs,out) end
for pass=1,2 do
    collectgarbage()
    local times, total, count = {}, 0, 0
    for _,raw in ipairs(inputs) do
        engine.reset_decode_cache()
        for i=1,#raw do
            local prefix = raw:sub(1,i)
            if profile_start then profile_start() end
            local start = os.clock()
            local result = engine.decode(prefix,false,"")
            if profile_stop then profile_stop() end
            local ms = (os.clock()-start)*1000
            times[#times+1], total = ms, total+ms
            out:write(prefix)
            for _,item in ipairs(result) do
                out:write(("\t%q %.17g"):format(item.text,item.score))
                count=count+1
            end
            out:write("\n")
        end
    end
    assert(engine.model_status().loaded and count>0)
    table.sort(times)
    print(#times,count,total/#times,times[math.ceil(#times*.95)])
end
out:close()
