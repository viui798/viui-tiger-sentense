charset_comment_filter = require("charset_comment_filter") --Unicode閸掑棗灏幓鎰仛
core2022 = require("core2022_filter") --閼奉亜鐣炬稊澶婄摟缁楋箓娉︽潻鍥ㄦ姢閿涘牆鐖堕悽銊ョ摟闂嗗棴绱?
-- dz_ci = require("dz_ci_filter") --閸楁洖鐡уΟ鈥崇础 鏉╂瑤閲滈崚顐ゆ暏閿涘本婀侀梻顕€顣介惃?
number_translator = require("number")
lua_unicode_display_filter = require("unicode_display")  --Unicode缂傛牜鐖滈幓鎰仛
calculator_translator = require("calculator_translator")  --缁犫偓閺勬捁顓哥粻妤€娅?
exe_processor = require("exe")  -- 缂冩垿銆夐崥顖氬З閸?

-- 快符

-- 韫囶偆顑?

-- 閾忓孩鏆ｉ崣?
local tiger_sentence = require("tiger_sentence")
tiger_claw_snapshot = tiger_sentence.claw_snapshot
tiger_sentence_processor = tiger_sentence.processor_component
tiger_sentence_translator = tiger_sentence.translator
tiger_sentence_ascii = tiger_sentence.ascii_component
-- 只在提前上屏的文字仍暂存在编码区时过滤候选。
tiger_sentence_buffer_filter = {
    func = tiger_sentence.buffer_filter,
    tags_match = function(_, env)
        return (env.engine.context:get_property("tiger_sentence_buffered_text") or "") ~= ""
    end,
}

-- 拼音反查：五阶模型整句引擎（第二实例 + 键位转换，见 lua/tiger_sentence_pinyin.lua）
tiger_sentence_pinyin_translator = require("tiger_sentence_pinyin").translator
tiger_sentence_dispatch = require("tiger_sentence_dispatch")
shijian2_translator = tiger_sentence_dispatch.shijian2

input_statistics = require("input_statistics")

-- 虎单：候选不足时 ; / ' 顶字（见 lua/tiger_symbol_select.lua）
tiger_symbol_select = require("tiger_symbol_select")

-- 虎单/虎词：辅助开关跨会话记忆（见 lua/option_persist.lua）
option_persist = require("option_persist")

-- 加词模块（` 前缀造词 + 内存词库即时生效）
local tiger_zaoci = require("tiger_zaoci")
tiger_zaoci_processor = tiger_zaoci.processor
tiger_zaoci_translator = tiger_zaoci.translator -- 跨统计窗口主动刷新统计数据

-- 虎码 + 拼音反查混输（原型）
tiger_mixed_translator = require("tiger_mixed").translator

-- 双引号全字集反查前缀（见 lua/yin_full.lua）
yin_full = require("yin_full")

-- 统计的链首计键处理器（见 lua/input_statistics_proc.lua）
input_statistics_proc = require("input_statistics_proc")

-- 虎整句统一辅助注释滤镜（合并 chaifen / charset_comment_filter / unicode_display，带 tags_match 短路）
tiger_sentence_aux_filter = require("tiger_sentence_aux_filter")

-- 虎整句辅助处理器分发器（recognizer 前 5 合 1、后 2 合 1，减少每键 FFI 往返）
local tiger_sentence_proc_dispatch = require("tiger_sentence_proc_dispatch")
tiger_sentence_pre_processor = tiger_sentence_proc_dispatch.pre
tiger_sentence_post_processor = tiger_sentence_proc_dispatch.post
