local inputs = {}
local engine, codes
if ... == "tiger" then
    engine = require("tiger_sentence")
    engine.ensure_lexicon(nil)
    codes = {}
    for line in io.lines("tiger_sentence.codes.txt") do
        local char, code = line:match("^([^#%s]+)\t([a-z]+)$")
        if char and (not codes[char] or #code < #codes[char]) then codes[char] = code end
    end
else
    engine = require("tiger_sentence_pinyin")._engine_for_test()
end
engine.set_model_enabled(true)
for line in io.lines("tools/pinyin_bench_cases.txt") do
    local raw = assert(line:match("\t(.+)$"))
    if codes then
        raw = line:match("^[^\t]+"):gsub(utf8.charpattern, function(c) return assert(codes[c]) end)
    end
    inputs[#inputs+1] = raw
end
return engine, inputs
