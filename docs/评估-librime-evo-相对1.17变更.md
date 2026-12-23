# librime-evo 相对官方 1.17.0 的变更说明

> 核对对象：`amzxyz/librime-evo` `main`（`b3f2f3d8`，2026-11-29）
> 基线：`rime/librime` `1.17.0`（`33e78140`，2026-06-05）
> 方法：`git merge-base` 确认基线正好是 1.17.0，`git log` / `git diff` 逐条归类
> 说明：本文只描述代码事实；带「作者称」的是提交信息里的自述数据，未独立复测
> 注意：evo 是 amzxyz 的个人 fork（README 自述「not the official Rime project」），且其 README 的
> 「Changes from upstream」仍是 TODO 占位，没有官方变更清单——本文是按提交历史逆向整理的

## 概览

| 项 | 值 |
|---|---|
| 提交总数 | **186**：evo 自有 **96** 条；上游已合入 master **72** 条；其余 **18** 条为上游待合并 PR 与构建/CI 调整 |
| 代码量 | 289 个文件，**+33,974 / −3,426**（`src/` 189 个文件，+20,341 / −2,701） |
| 时间跨度 | 2026-06-05 ~ 2026-11-29（evo 自有提交从 2026-07-28 起，主体集中在 10 月底之后） |
| 分支/tag | `main` = `dev` = `latest`，同一个提交 |
| 配套插件 | `amzxyz/librime-evo-lua`（固定 LuaJIT）、`amzxyz/librime-evo-octagram`、`rime/librime-predict` |

一句话概括：evo 不是「1.17 加几个补丁」，而是围绕**辅助码、词库编译体系、用户词三模式**做了一次内核级重构，同时吃进了 1.18 开发线的上游提交。代价是**移除 OpenCC / simplifier**、Prism 格式升到 8.0、C ABI 追加扩展。

如果只看六条：

1. **辅助码独立成子系统**：直接辅助 / 后置辅助 / 多组编译 / 运行时可切换，不再编进 `table.bin`。
2. **`build:` 根节点 + 注册式编译器**：词典、辅助码、rewrite、packs 统一编译调度；packs 独立 `table.bin`，作者称部署 13s → 1.5s。
3. **用户词三模式**（manual / auto / off）+ 五字段 UserDB + 手动排序 + 逐段造词 + TSV 同步。
4. **移除 OpenCC 与 `simplifier`**：改用 `charset` 策略与 `rewriter`；所有 `simplifier@xxx` 配置失效。
5. **Prism 7.0 / 8.0**：编码收窄（严格子集）与运行时模糊音分组，旧 `.bin` 需重新部署。
6. **前端 C API 扩充**：候选预览、编码选择、类型组、候选编辑、部署结果、资源预热——全部追加式，不破坏旧槽位。

---

## 一、evo 自有变更（96 条）

### 1.1 辅助码（AUX）成为独立子系统

以前辅助码只能编进 `table.bin`，evo 把它拆成独立存储与独立编译：

- **直接辅助**：主码后直接接辅助码，不必编译进 table（`032224a`）；按末音节完整性合并词语直接辅助候选（`b7d7009`），支持全拼/双拼/简拼。
- **后置辅助**：反引号引导的尾码段（`AuxiliarySuffixSegmentor`），`trigger` 默认是反引号（`3d98bf3`）。
- **独立字典**：新增 `AuxiliaryDb`（`src/rime/dict/auxiliary_db.*`），AUX 字典单独存储，预留多输入类型 × 多辅助码的结构化编译（`444ebc1`）；一次可编译多组（`49bf9ac`）。
- **词典结构**：新增 `AuxiliaryMatcher`，统一直接/间接辅助的查询与匹配；`aux/` 下增加 `//abbrev` 写法以适配两位辅助码低权重（`2a76a31`）。
- **开关**：最终收敛为互斥三态 `direct_aux_mode: off | char | word`（`dac1e7d`），字辅、词辅、后缀辅助相互独立；`8faad7e` 让词语直接辅助可实时切换。
- **搜索策略**：整句搜索与 AUX 展示排序分离；同片段有普通匹配时弱 AUX 作为回退，避免高词频挤占搜索额度（`9eb43b2`）。
- **显示编码**：支持按组反查辅助码的显示编码，`display` 标记独立于 `abbrev` 排序属性（`4370095`）。

### 1.2 词库编译与部署重构（`build` 根节点）

- **schema 新增 `build:` 根节点**，统一组织词典、辅助码、rewrite 资源与 packs 的编译；翻译器只是「使用方」，不再参与次点编译入口（`42b2129`）。
- **`packs` 语义变更**：从原来的独立机制改为挂在 `build` 词库编译下；prism 与主词库合并（任何词条都能打出来），`table.bin` 独立生成 `xxx.packs.table.bin`，命名空间与词库名绑定。作者称因此**主词库 80M + 自维护 1M 的场景，部署从 13s 缩短到 1.5s**（`8e122c2`）。
- **注册式编译器**：`BuildCompiler` + `BuildPlan` / `CompileUnit`，按 `build/<type>` 注册，统一收集资源、产物、内存估算与方案归属（`837650b`）。
- **插件部署生命周期**：插件可显式参与独立部署，支持与声明顺序无关的编译依赖、失败传播、同步通知（`4122d94`，中文说明见 `docs/deployment.zh-CN.md`）。
- **诊断**：补齐配置与资源编译失败诊断，输出完整依赖链与失败节点（`1bcd29b`）；辅助码编译遵循强制重建参数（`4b852d9`）。
- **性能**：同步上游哈希去重算法（`80885d5`）、上游 #1274 的部署内存优化（`1f55525`）。

### 1.3 用户词与学习（三模式 + 五字段）

- **三种运行模式**：`manual`（纯手动排序）、`auto`（自动学习 + 手动排序并行）、`off`（关闭用户词）（`628a344`）。
- **UserDB 五字段**：自动学习次数、动态权重、学习时间、手动固定位置、手动操作版本——自动学习与手动排序彻底解耦。
- **手动排序**：固定位置、上移/下移、位置交换、取消手排。
- **造词**：支持逐段选字造词，手动/自动共用入口；手动只更新 commits，自动沿用上屏调频，**整句候选直接上屏时不生成新词**（`cd1ece8`）。
- **删除**：`Ctrl+Delete` 以负次数标记删除，`Shift+Delete` 清除手排；同次数删除标记在同步时优先于旧记录。
- **多设备同步**：手排以最新操作版本为准，自动学习数据独立合并；采用五字段 TSV 导入/导出（`628a344`、`41065c0`）；同步时只处理方案实际引用的用户词典，排除统计库与关闭用户词的翻译器（`9d50365`）。

### 1.4 Prism 与检索

- **Prism 7.0「编码选择」**：编译严格子集编码关联（S(b) ⊂ S(a) 才可作为 a 的收窄），写入独立偏移索引 + 字符串池，部署阶段完成精确子集验证；运行时无哈希缓存、无锁。旧 Prism 仍可读，但无收窄能力（`a13db5e`，`docs/code_choice.zh-CN.md`）。
- **Prism 8.0「模糊组」**：32 位描述符改为 flags，4–19 位表示模糊组需求，每 Prism 按规则首次出现顺序分配 bit（`770a1d3`，`docs/fuzzy-types-design.zh-CN.md`）。
- **`max_key_length` 元数据**（上游 `89b2fbd`）。
- **检索微优化**：`GetValue` 接受 `string_view`（`7beb718`）；遍历展开节点时不再重建完整 key，减少临时子串分配（`1d0df6e`）。
- **反查/预测排序**：反查读音按词库权重稳定排序（`b6e128a`）；预测查询首次候选延迟开启堆排序，`Skip()` 后恢复原始插入顺序（`b5bd4e6`）。

### 1.5 字符集与简繁：OpenCC 整体移除

- **移除 OpenCC 与 `simplifier` 组件**（`e9e38e9`）。注册表里已无 `simplifier`，`src/rime/gear/simplifier.*` 不存在，CMake 不再引用 OpenCC。
- 取而代之：
  - **原生字符集准入** `charset_policy`（`070712e`、`76ed0c0`）：通过 `build: $charset: {type: rewrite, files: [...]}` 编译普通 UTF-8 TSV，再用 `charset: {data: $charset, rules: [...]}` 挂到 translator；只过滤系统词典中恰好一个汉字的词条，组句词图在同音词截取与语言模型评分前完成准入（`docs/charset.zh-CN.md`）。
  - **`rewriter` 滤镜**（`src/rime/gear/rewriter.*` + `src/rime/dict/rewrite_store.*`）：用 `build/rewrites` 声明资源，滤镜通过 `data` 引用独立 `.rewrite.bin`；支持有序阶段、内容指纹、增量匹配与原子更新（`5edb26f`、`701e790`）。
- 旧式扩展区字符滤镜 `charset_filter` 被删除（`76ed0c0`）。

### 1.6 输入类型、运行时设置与开关

- **方案级输入类型** `input_types`：一个方案里用 option 互斥切换多套输入类型；`algebra` / `aux_algebra` 内部可设子列表，程序按列表生成多个 prism 变量（`804544f`、`724edb7`）。
- **`runtime_settings`**：类型组支持 `prism` / `boolean` / `single` / `multiple`，按 schema 持久化到 `var/type_groups/<schema>/<group>`；提供枚举与选择 API（`a68c1fe`、`c61a212`、`f8c745f`）。
- **普通开关按方案记忆**：恢复 `var/schema_options/<schema_id>/<option>`；`switcher/save_options` 废弃，`set_option` 只改变运行时状态，主动记忆走 `select_switch`（`ae7bc97`、`343a4be`）。
- **模糊音分组**：原 `fuzz` 改名 `weak`（旧写法不再支持），新增有启用条件的 `fuzzy` 派生运算；模糊组最多 16 组，ID 由方案定义，内核不预设任何编码关系（`770a1d3`）。
- **原生设置菜单**：`runtime_settings` 支持有序值与显示名（`5da9ba9`），定义复用、按需加载输入资源（`46380d8`），模糊音组合的拼写视图按需复用（`b3f2f3d`）。

### 1.7 新增处理器

| 组件 | 作用 | 配置 |
|---|---|---|
| `keypad_processor` | 小键盘策略，放在 `key_binder` 之前 | `keypad_processor/mode: auto \| compose \| select`，默认 `select` |
| `partial_commit` | 按需提交：`Ctrl+数字` 提交句子前几个字，可设热键以词定字上屏首尾 | `partial_commit/control_digits`、`first_key`、`last_key` |
| `auxiliary_suffix_segmentor` | 后置辅助码 `` ` `` 尾段切分 | `trigger`（默认 `` ` ``） |

### 1.8 前端 C API（全部为追加式，不破坏既有槽位）

`get_candidate_preview` / `free_candidate_preview`、`get_code_choices` / `free_code_choices` / `select_code_choice`、`get_type_option` / `get_type_options` / `select_type_option`、`edit_candidate`、`get_deployment_result` / `free_deployment_result` / `deployment_has_other_failure`、`get_initial_schema`、`prewarm_schema` / `free_string_list` / `release_prewarm`、`select_switch`。

约束写在 `docs/frontend-api.zh-CN.md`：新函数只能追加到 `RimeApi` 末尾，不得改变既有函数槽位、签名或结构体布局；扩展数据用独立结构体 + 配套释放函数；前端用 `RIME_API_AVAILABLE` 做运行时检查。**公共 C ABI 兼容 ≠ 内部 C++ 插件 ABI 或数据格式兼容。**

---

## 二、同步自上游的变更（90 条）

其中 **72 条已合入上游 `master`**，**18 条是上游尚未合并的 PR 与构建/CI 调整**（如 #1260、#1272、#1276、#1279，以及 spdlog 替换 glog、CMake 3.25、Windows 告警修复）。这部分不是 evo 的发明，了解即可：

- **和弦输入**：`streaming_chord_processor`（双角色键、开放和弦后的分隔符、动作后缀、双击吞键防幽灵空格）、`chord_composer` 工厂分派、`ascii_composer` 的 `commit_raw_input`。
- **拼写运算**：`calculus` 修复 xlit 定长缓冲 bug、`reorder` 规则去重；`syllabifier` / `script_translator` 输入规范化（canonicalize）。
- **候选/引擎**：`CandidatePreview` API（内联预编辑）、`Shadow` 候选递归解包、组件创建耗时统计、按运行时条件启用组件、合成键不再写 `thru` 历史。
- **词典**：编译提速与内存下降（#1272 / #1274）、哈希去重、`reverse_lookup` 按分隔符切分、用户词典忽略权重极小的条目、保留无权重 `custom_phrase`。
- **构建/依赖**：C++20、CMake 3.25、Boost 1.92、yaml-cpp 0.9、googletest 1.18、leveldb 更新、**spdlog 替换 glog**、Windows ARM64 CI、Debian 13 Docker。
- **其他**：`key_binder` 翻页后恢复句点、`charset_filter` 命名空间判断修复、`rime_api_console` 交互式补全、LevelDB 打开失败时尝试恢复。

> 注：上游 1.18.0 已于 2026-11-25 发布（`1c0a468e`），但**不在 evo 的历史里**；evo 是选择性合入上游提交，不是整包 rebase。

---

## 三、破坏性变更与迁移清单

| 变更 | 影响 | 迁移动作 |
|---|---|---|
| **移除 OpenCC / `simplifier`** | 所有 `simplifier@xxx` 组件失效（拼音注释、emoji 等；本项目简繁走 Lua，不受此影响） | 改用 `rewriter` + `build/rewrites`，或保留旧内核 |
| **移除 `charset_filter`** | 依赖该组件（非 Lua 版）的滤镜链断裂 | 改用 `charset` 策略（`build: type: rewrite`） |
| **Prism 4.0 → 8.0** | 7.0 在 Metadata 尾部加编码选择索引（+16 字节），8.0 把描述符改为 flags 存模糊组；`Table/4.0`、`Reverse/3.1` 未变 | 原字段位置保留，旧版通常仍可读但用不到新能力；切换内核后建议整方案重新部署 |
| **`switcher/save_options` 废弃** | 旧的开关持久化白名单不再生效 | 用 `select_switch`；或继续用 lua `option_persist` |
| **`schema/dependencies` 移除** | 依赖该键的方案配置无效 | 改用 `build` 节点声明 |
| **Lua 插件换成 `librime-evo-lua`（LuaJIT）** | 与原版 `librime-lua`（Lua 5.4）不是同一二进制 | 需按 LuaJIT/5.1 语法自检；`utf8` 由插件提供兼容层 |
| **`fuzz` 改名 `weak`** | 旧 `fuzz` / `derive/.../fuzz` 不再支持 | 改写成 `weak` / `fuzzy` |
| **C ABI 只追加** | 旧前端仍可跑，但用不到新接口 | 想用类型组/预热/编码选择需重编前端 |

---

## 四、对「芝士虎整」的直接影响

按当前仓库状态逐项对照：

1. **会直接坏掉的**：`tiger.schema.yaml:126` 的 `simplifier@pinyin`（拼音注释）与 `:129` 的 `simplifier@emoji_cn`（emoji）。evo 注册表里没有 `simplifier`，这两个滤镜会让组件创建失败。`tigress.schema.yaml` 同理。
2. **不受影响的**：`lua_filter@*wanxiang.charset_filter` 与 `super_replacer` 是 Lua 实现，不依赖上游 `charset_filter` / OpenCC；`reverse_lookup_filter`、`uniquifier` 仍在。
3. **可能冲突的**：`lua/option_persist.lua` 自己写 `<schema>.options.yaml`，与 evo 的 `var/schema_options/<schema>` 是两套记忆。并存不一定出错，但会出现「谁最后写谁生效」，需要二选一。
4. **需要冒烟测试的**：`lua_translator@tiger_sentence_dispatch` 及 5,453 行引擎要在 **LuaJIT** 下跑。好消息是 `tiger_sentence_fivegram.lua` 头部已注明「intentionally avoids string.pack/unpack so LuaJIT 5.1 can use it」；`utf8.len/char/codes` 由 evo-lua 的 `lua-compat` 提供。仍需实测 `goto`、`table.unpack`、整数除法等 5.1 差异点。
5. **性能预期**：GC 分摊不在内核，而在 **`librime-evo-lua`**——`LuaTranslation` 析构时每 256 次做一次全量 `lua_gc(LUA_GCCOLLECT)`，其余走 `gc_step(32)`（`src/lua_gears.cc:29-34`）。这与官方 `librime-lua` #431 的分摊思路一致，所以「换 evo」确实能拿到那 84%~94% 的每键收益，但收益来自插件，不是内核重构。
6. **不能直接替换鼠须管自带的 librime**：evo 的 `.dylib` 需要与前端一起编译/签名；Squirrel 官方包里的 `librime.1.dylib` 不能直接换成 evo（C++ 插件 ABI 与前端 API 都变了）。

---

## 五、几个容易被误读的数字

- **「13s → 1.5s」** 是 `packs` 增量部署的实测（主词库 80M + 新增 1M），不是打字延迟。
- **「部署内存下降」** 来自上游 #1274，evo 只是同步。
- **「模糊音运行时切换」** 是方案层能力（`runtime_settings` + Prism 8.0），与旧 `fuzz` 的降权语义不同：`weak` 保持降权，`fuzzy` 不降权但有启用条件。
- **「移除 Lua」是误读**：移除的是「Lua 对 OpenCC 的依赖」和内核里的旧 Lua 开关查询接口，Lua 插件整体迁到独立仓库并固定 LuaJIT。

---

## 六、复核命令

```bash
git clone --filter=blob:none https://github.com/amzxyz/librime-evo.git
cd librime-evo
git remote add upstream https://github.com/rime/librime.git
git fetch upstream tag 1.17.0
git merge-base 1.17.0 HEAD                 # 33e78140…，正好是 1.17.0
git rev-list --count 1.17.0..HEAD          # 186
git shortlog -sn --no-merges 1.17.0..HEAD  # 96 条 amzxyz + 90 条其他作者
git diff --shortstat 1.17.0..HEAD          # 289 files, +33974 −3426
```

关键提交：`628a344`（用户词三模式）、`8e122c2`（packs）、`42b2129`（build 节点）、`e9e38e9`（移除 OpenCC）、`a13db5e`（Prism 7.0）、`770a1d3`（Prism 8.0 + 模糊音）、`dac1e7d`（`direct_aux_mode`）、`f8c745f`（runtime_settings）、`2963537`（前端 API 汇总）。

---

## 七、要不要用：三条判断

1. **只为提性能 → 不值得整包迁移。** 每键收益主要来自 `librime-evo-lua` 的 GC 分摊，而不是内核重构；官方 `librime-lua` 带 #431 的版本能拿到同一档收益，方案零改动。为它换内核，要先赔上 OpenCC / simplifier 迁移与 Prism 重部署。
2. **要方案层新能力 → 值得评估。** 直接/后置辅助码、多输入类型共用一套方案、用户词手动排序、逐段造词、`runtime_settings`，这些在官方 1.17 上没有等价物，自己用 Lua 复刻成本更高。
3. **要分发给普通用户 → 目前不现实。** 它是内核 fork，必须自建前端/发行版；官方鼠须管、小狼毫、同文都不能直接塞进去。适合「自己维护一套前端」或「只服务自己的方案」的场景。
