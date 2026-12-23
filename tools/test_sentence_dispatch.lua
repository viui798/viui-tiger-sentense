-- Verify call order, lazy yields and cleanup with controlled translator doubles.
-- Real candidate equivalence is checked separately by snapshot_rime_pipeline.cpp.
local repo = arg[1] or "."
package.path = repo .. "/lua/?.lua;" .. package.path
local calls, output = {}, {}
local sentinel = {}
package.loaded.tiger_sentence_pinyin = { translator = function(input, seg, env)
    assert(env == sentinel)
    calls[#calls + 1] = "pinyin"
    if seg.reverse then yield({text = input, quality = 7, preedit = "`" .. input}) end
end }
local active = false
package.loaded.tiger_mixed = { translator = { func = function(input, seg, env)
    assert(env == sentinel)
    calls[#calls + 1] = "mixed"
    if not input:find("`", 1, true) or seg.reverse then active = false; return end
    active = true
    yield({text = "mixed", quality = 9, preedit = input})
end } }
yield = coroutine.yield
function Candidate(kind, start, finish, text, comment)
    return {type = kind, start = start, _end = finish, text = text, comment = comment}
end
local dispatch_module = require("tiger_sentence_dispatch")
assert(not package.loaded.shijian2, "calendar eagerly loaded")
local dispatch = type(dispatch_module) == "function" and dispatch_module or dispatch_module.func
-- Calculator runs in an isolated sandbox and must not pollute _G.
assert(_G.irange == nil and _G.min == nil, "calculator must not pollute _G")
local checks = 0
for _, case in ipairs({{"abc", false, 0}, {"nihao", true, 1},
    {"fj`ia", true, 1}, {"je`nihao", false, 1}, {"nihao", true, 1},
    {"je`nihao", false, 1}, {"abc", false, 0},
    {"", false, 0}, {"=", false, 0}, {"=1+", false, 0},
    {"=1+2", false, 1, "1+2=3"}, {"=sqrt", false, 0},
    {"=sqrt(", false, 0}, {"=sqrt()", false, 0},
    {"=sqrt(9)", false, 1, "sqrt(9)=3"}, {"=1%0", false, 0},
    {"=1%02", false, 1, "1%02=1"}, {"=max({1,7,2})", false, 1, "max({1,7,2})=7"},
    {"=range(0,3,0)", false, 0}, {"=range(0,3,-1)", false, 1, "range(0,3,-1)={}"},
    {"=range(0,1e9)", false, 0}, {'=os.execute("echo hi")', false, 0},
    {"=range(3,0,-1)", false, 1, "range(3,0,-1)={3, 2, 1}"},
    {"=range(3)", false, 1, "range(3)={0, 1, 2}"},
    {'="abc"', false, 1, '"abc"="abc"'}, {"=1>2", false, 1, "1>2=false"}}) do
    calls, output = {}, {}
    local co = coroutine.create(dispatch)
    local ok, value = coroutine.resume(co, case[1], {reverse = case[2], start = 0, _end = #case[1]}, sentinel)
    while coroutine.status(co) ~= "dead" do
        assert(ok, value)
        if case[2] then assert(not active, "reverse yield delayed mixed cleanup") end
        output[#output + 1] = value
        ok, value = coroutine.resume(co)
    end
    assert(ok, value)
    assert(table.concat(calls, ",") == "mixed,pinyin", "call order/cleanup lost")
    assert(#output == case[3], "wrong candidate count for " .. case[1])
    if case[4] then assert(output[1].text == case[4], output[1].text) end
    if case[2] then assert(output[1].quality == 7 and output[1].preedit == "`" .. case[1]) end
    if not case[1]:find("`", 1, true) then assert(not active, "mixed state retained") end
    checks = checks + 1
end
assert(not package.loaded.shijian2, "non-calendar input loaded calendar")
for _, command in ipairs({"/date", "/time", "N199105"}) do
    local run = coroutine.wrap(dispatch)
    local first = run(command, {start = 0, _end = #command}, sentinel)
    assert(first and first.text and first.text ~= "", "missing calendar candidate for " .. command)
    while run() do end
    checks = checks + 1
end
assert(package.loaded.shijian2, "calendar module not cached")
print(string.format('{"status":"passed","dispatch_cases":%d}', checks))
