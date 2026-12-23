local native = assert(package.loadlib(arg[1],"luaopen_tiger_codes"))()
local reference = dofile("lua/tiger_sentence_pinyin_index.lua")
local function read(path)
    local f=assert(io.open(path,"rb"))
    local s=f:read("*a")
    f:close()
    return s
end
for _,scheme in ipairs({"codes","flypy","zrm"}) do
    local prefix="models/pinyin."..scheme
    local idx,dat,pool=read(prefix..".idx"),read(prefix..".dat"),read(prefix..".pool")
    local ref=assert(reference.open(prefix..".idx",prefix..".dat",prefix..".pool"))
    local lookup,has=native.open(idx,dat,pool)
    local keys,count={},0
    for i=0,ref.code_count-1 do
        local pos=21+#ref.lengths+32*i
        local key=idx:sub(pos,pos+23):gsub("%z+$","")
        keys[#keys+1]=key
        local a,b=assert(ref.lookup(key),"lua "..key),assert(lookup(key),"cpp "..key)
        assert(#a==#b,key)
        for j,v in ipairs(a) do
            for _,k in ipairs({"t","optimal","primary","abbrev"}) do assert(v[k]==b[j][k],key) end
        end
        count=count+#a
        local tail=key:sub(1,-2)
        assert(has(tail)==ref.has_prefix(tail) and has(key) and not lookup(key.."!"),key)
    end
    assert(count==ref.entry_count)
    local function time(fn)
        collectgarbage()
        local start=os.clock()
        for _,key in ipairs(keys) do assert(fn(key)) end
        return (os.clock()-start)*1000
    end
    print(scheme,#keys,count,time(ref.lookup),time(lookup))
end

local entries={}
for i=1,12 do entries[i]={t=i==4 and "多字" or "字",r=i,abbrev=i==3} end
local lex={lengths={1,2},codes={a=entries,ab=entries},auto_select_min_code_length=2}
local function check(raw,rank,n,boundary)
    local edges=native.scan(lex,raw,0,-1,true)
    if n==0 then assert(#edges==0,raw);return end
    assert(#edges==1 and #edges[1]==n and edges[1].boundary==boundary,raw)
    assert(edges[1].rank==rank and (rank==0 or edges[1][1].r==rank),raw)
    assert(#native.scan(lex,raw,0,boundary,true)==0)
end
check("a",0,12,1)
check("ax",0,0)
check("ab",0,12,2)
check("abx",0,10,2)
check("ab;",2,1,3)
check("ab'",3,1,3)
check("ab0",10,1,3)
check("ab12x",12,1,4)
check("ab0002",2,1,6)
check("ab99",0,0)
check("ab'x",0,0)
lex.strict_abbreviation=true
check("ab'",0,0)
lex.allow_abbreviation_edges=true
check("ab'x",3,1,3)
lex.allow_short_positions={[0]=true}
check("ax",0,1,1)
print("selectors, abbreviation and short edges passed")

package.path="./lua/?.lua;"..package.path
rime_api={get_user_data_dir=function() return "." end}
arg[4]="codes"
dofile("tools/fivegram/install.lua")
local api=require("tiger_codes")
local build=api.build
local checked=0
api.build=function(dict)
    local t=os.clock()
    local idx,lists=build(dict)
    local ms=(os.clock()-t)*1000
    assert(idx)
    for key,list in pairs(dict) do
        assert(lists[api.indexOf(idx,key)]==list,key)
        checked=checked+1
    end
    assert(api.indexOf(idx,"!")==0)
    print("Tiger keys",checked,"build ms",ms)
    return idx,lists
end
require("tiger_sentence").ensure_lexicon(nil)
assert(checked>0)
