-- Sample VM instructions, not wall time. C functions are opaque.
local hits,total={},0
function profile_start()
    debug.sethook(function()
        local f=debug.getinfo(2,"Sl")
        local key=f.short_src..":"..f.linedefined
        hits[key]=(hits[key] or 0)+1
        total=total+1
    end,"",1009)
end
function profile_stop()
    debug.sethook()
end
dofile("tools/fivegram/decode.lua")
local keys={}
for k in pairs(hits) do keys[#keys+1]=k end
table.sort(keys,function(a,b) return hits[a]>hits[b] end)
for i=1,math.min(15,#keys) do print(keys[i],("%.1f%%"):format(100*hits[keys[i]]/total)) end
