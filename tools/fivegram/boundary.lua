-- Inclusive CPU times. finish includes beam. Count work separately from timings.
arg[4]=arg[4] or "codes"
local original=dofile
local stats={}
local function wrap(t,key)
    local f=t[key]
    local s={calls=0,ms=0,items=0}
    stats[key]=s
    t[key]=function(...)
        local start=os.clock()
        local x,y,z=f(...)
        s.ms=s.ms+(os.clock()-start)*1000
        s.calls=s.calls+1
        if key=="queue" then s.items=s.items+#select(3,...)
        elseif key=="finish" then s.items=s.items+#x end
        return x,y,z
    end
end
function dofile(path)
    local t=original(path)
    if path=="tools/fivegram/beam.lua" or path=="tools/fivegram/state.lua" then
        wrap(t,"queue")
        wrap(t,"finish")
    elseif path=="tools/fivegram/install.lua" then
        local api=require("tiger_codes")
        wrap(api,"scan")
        if arg[4]=="state" then wrap(api,"path") end
        local noop=api.noop
        local start=os.clock()
        for i=1,1000000 do noop(i,i,i,i,i) end
        print("empty C call incl loop ns",(os.clock()-start)*1000)
        local m=require("tiger_sentence_fivegram")
        local load=m.load
        m.load=function(...)
            local model=load(...)
            wrap(model,"beam")
            wrap(model,"evaluate")
            return model
        end
    end
    return t
end
original("tools/fivegram/decode.lua")
for k,s in pairs(stats) do print(k,s.calls,s.items,s.ms) end
