-- Test shrinking and extending the same cache with evidence enabled.
return function(engine, inputs, out)
    local calls,reused=0,0
    local last_raw
    function decode_stats(raw,keep)
        calls=calls+1
        if keep>0 then reused=reused+1 end
        if raw:find("[;'0-9]$") and raw~=last_raw then assert(keep==0) end
        last_raw=raw
    end
    for index,raw in ipairs(inputs) do
        engine.reset_decode_cache()
        local function check(prefix)
            if (arg[4]=="state" or arg[4]=="unified") then collectgarbage("collect") end
            local result = engine.decode(prefix,true,"")
            out:write(prefix)
            for _,item in ipairs(result) do
                out:write(("\t%q %.17g %.17g %.17g"):format(item.text,item.score,
                    item.confidence_score,item.early_commit_confidence_score))
            end
            local e=result.early_commit_evidence
            if e then
                out:write(("\t%q %.17g"):format(e.proposal,e.proposal_share))
                for _,key in ipairs({"neutral_incomplete_tail","merged_incomplete_tail",
                    "neutral_low_confidence","confidence_truncated"}) do
                    out:write(" ",tostring(e[key]))
                end
                for _,v in ipairs(e.prefixes) do
                    out:write(("\t%q %d %.17g %.17g %.17g"):format(v.text,v.raw_length,
                        v.share,v.base_share,v.boundary_share))
                end
            end
            out:write("\n")
        end
        check(raw)
        for i=#raw-1, math.max(1,#raw-3), -1 do check(raw:sub(1,i)) end
        check(raw)
        if index<=3 then
            for _,suffix in ipairs({";","'","0","12","","x",""}) do check(raw..suffix) end
            for _,suffix in ipairs({"2zhhmn","2zhhmnx","2zhhmn","22zhhmn",";zhhmn",";zhhmnx"}) do
                check(raw..suffix)
            end
            check("")
            check(raw)
        else
            local mid=#raw//2
            check(raw:sub(1,mid).."x"..raw:sub(mid+2))
            check(raw)
        end
        engine.reset_decode_cache()
        engine.decode(raw,false,"")
        check(raw)
    end
    if arg[4]=="unified" then assert(calls>0 and reused>0,"inactive native cache") end
    assert(engine.model_status().loaded)
    out:close()
end
