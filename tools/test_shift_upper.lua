-- Shift 大写直出回归（2026-11-26）
--
-- 覆盖：
--   ① 三种前端送键方式：Shift+a / 直接发 "A" / 裸 Shift_L 后接小写字母；
--   ② 桌面端单击 Shift 切中英（按下后松开）不能被当成大写键；
--   ③ 组合中、西文态、Ctrl/Alt/Super 组合键一律放行；
--   ④ 裸 Shift 记账按引擎隔离，切方案/多引擎不串状态。
--
-- 运行：lua tools/test_shift_upper.lua .
local repo = arg[1] or "."
package.path = repo .. "/lua/?.lua;" .. package.path

local shift = require("shift_upper")

local checks = 0
local function check(ok, message)
  checks = checks + 1
  assert(ok, message)
end

local function make_env(opts)
  opts = opts or {}
  local state = {
    composing = opts.composing or false,
    ascii = opts.ascii or false,
    committed = {},
  }
  local env = {
    engine = {
      context = {
        is_composing = function() return state.composing end,
        get_option = function(_, name)
          return name == "ascii_mode" and state.ascii or false
        end,
      },
      commit_text = function(_, text)
        state.committed[#state.committed + 1] = text
      end,
    },
  }
  shift.init(env)
  return env, state
end

local function key(repr, opts)
  opts = opts or {}
  return {
    repr = function() return repr end,
    release = function() return opts.release or false end,
    ctrl = function() return opts.ctrl or false end,
    alt = function() return opts.alt or false end,
    super = function() return opts.super or false end,
  }
end

local function press(env, repr, opts)
  return shift.processor(key(repr, opts), env)
end

-- ① 字母带 Shift 修饰
do
  local env, state = make_env()
  check(press(env, "Shift+a") == 1, "Shift+a 应被接管")
  check(#state.committed == 1 and state.committed[1] == "A", "Shift+a 应上屏 A")
  check(press(env, "b") == 2 and #state.committed == 1, "后续普通字母不应再被当成大写")
end

-- ② 前端直接发大写键码
do
  local env, state = make_env()
  check(press(env, "A") == 1, "\"A\" 应被接管")
  check(state.committed[1] == "A", "\"A\" 应上屏 A")
end

-- ③ 裸 Shift 按下 + 小写字母
do
  local env, state = make_env()
  check(press(env, "Shift_L") == 2, "裸 Shift 应放行")
  check(press(env, "a") == 1, "Shift 后的第一个字母应被接管")
  check(state.committed[1] == "A", "应上屏 A")
  check(press(env, "b") == 2, "第二个字母应恢复普通输入")
end

-- ④ 桌面端单击 Shift（按下后松开）不能残留大写记账
do
  local env, state = make_env()
  check(press(env, "Shift_L") == 2, "Shift 按下应放行")
  check(press(env, "Shift+Release+Shift_L", { release = true }) == 2, "Shift 松开应放行")
  check(press(env, "a") == 2, "单击 Shift 后的第一个字母必须放行（切中英）")
  check(#state.committed == 0, "单击 Shift 不应上屏任何字符")
end

-- ⑤ 带修饰前缀的释放写法也要能清掉记账
do
  local env, state = make_env()
  press(env, "Shift_L")
  press(env, "Release+Shift_L", { release = true })
  check(press(env, "a") == 2, "Release+Shift_L 也应清掉记账")
  check(#state.committed == 0, "不应上屏")
end

-- ⑥ 普通小写字母不接管
do
  local env, state = make_env()
  check(press(env, "a") == 2, "无 Shift 的小写字母应放行")
  check(#state.committed == 0, "不应上屏")
end

-- ⑦ 组合中放行（不能把正在输入的编码吞掉）
do
  local env, state = make_env({ composing = true })
  check(press(env, "Shift+a") == 2, "组合中 Shift+a 应放行")
  check(#state.committed == 0, "组合中不应上屏")
end

-- ⑧ 西文态放行
do
  local env, state = make_env({ ascii = true })
  check(press(env, "Shift+a") == 2, "西文态 Shift+a 应放行")
  check(#state.committed == 0, "西文态不应由本模块上屏")
end

-- ⑨ 其他按键清掉「刚按过 Shift」的记账
do
  local env, state = make_env()
  press(env, "Shift_L")
  check(press(env, "1") == 2, "非字母键应放行并清记账")
  check(press(env, "a") == 2, "Shift 已被打断，字母应放行")
  check(#state.committed == 0, "不应上屏")
end

-- ⑩ Ctrl/Alt/Super 组合键放行
do
  local env, state = make_env()
  check(press(env, "Shift+a", { ctrl = true }) == 2, "Ctrl+Shift+a 应放行")
  check(press(env, "Shift+a", { alt = true }) == 2, "Alt+Shift+a 应放行")
  check(press(env, "Shift+a", { super = true }) == 2, "Super+Shift+a 应放行")
  check(#state.committed == 0, "组合键不应上屏")
end

-- ⑪ 记账按引擎隔离：一个引擎的 Shift 不能影响另一个引擎
do
  local env1, state1 = make_env()
  local env2, state2 = make_env()
  press(env1, "Shift_L")
  check(press(env2, "a") == 2, "另一个引擎的小写字母不应被 env1 的 Shift 影响")
  check(#state2.committed == 0, "env2 不应上屏")
  check(press(env1, "a") == 1, "env1 自己的记账仍应生效")
  check(state1.committed[1] == "A", "env1 应上屏 A")
end

-- ⑫ fini 清空记账；func 与 processor 是同一实现
do
  local env, state = make_env()
  press(env, "Shift_L")
  shift.fini(env)
  check(press(env, "a") == 2, "fini 后不应残留大写记账")
  check(#state.committed == 0, "不应上屏")
  check(shift.func == shift.processor, "func 应指向 processor")
end

print(string.format("shift_upper: %d checks passed", checks))
