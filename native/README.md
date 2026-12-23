# 原生五阶引擎（可选加速）

这个目录提供「原生虎整句」的独立版和 Claw 版。默认构建独立版。
两版都可以从用户目录加载，保持鼠须管应用包原样。

## 为什么单独抽出来

原来的原生引擎散在 `tools/fivegram/` 的实验脚手架里，和基准脚本、Tigcitr
外部检出、Lua 桥接混在一起。对外分发时那些东西都是噪声，而且
`claw_core.cmake` 需要 pin 一个外部仓库的具体提交。

使用 CMake 3.18 或更高版本配置构建。下文命令使用 Ninja。

| 依赖 | 用途 |
|---|---|
| librime 源码树 | 编译期头文件（`rime/translator.h` 等） |
| Boost 头文件 | librime 公共头包含 `boost/signals2` |
| X11 键名头文件 | `rime/key_table.h` 需要 `X11/keysym.h`，无需链接 X11 |
| C++ 编译器 | 独立版使用 C++17，Claw 版使用 C++20 |
| Lua 头文件 | 用户目录加载版需要，版本与宿主的 librime-lua 对应 |
| TigerClaw 引擎源码 | 仅 Claw 版需要，本次验证使用 Tigcitr 提交 `4e726330` |

链接期只需要宿主自己的 `librime.1.dylib`。

CMake 优先读取 Boost 的包配置，也支持仅安装头文件。若依赖位于非标准目录，
可传入 `-DBoost_INCLUDE_DIR=<包含 boost/ 的目录>` 和
`-DX11_KEYSYM_INCLUDE_DIR=<包含 X11/ 的目录>`。

## 两种加载方式

| 方式 | 产物 | 是否改前端 | 适用 |
|---|---|---|---|
| 应用包插件 | `rime-plugins/librime-tiger-native.dylib` | 需要放进前端包内 | 自带插件目录的前端 |
| **用户目录加载** | `user/libtiger-native.dylib` | **不需要** | 原版鼠须管、任何带 librime-lua 的前端 |

第二种是这个目录的重点。原理：

1. `rime.lua` 在用户目录里，由 librime-lua 执行。
2. 它用 `package.loadlib()` 加载用户目录下的 `.dylib`。
3. 该模块调用 `rime::Registry::instance().Register(...)` 注册组件。
4. librime 解析方案里的 `tiger_native_translator` 时就能找到它们。

模块用 `-undefined dynamic_lookup` 编译，`rime::` 符号从宿主进程解析，因此
不需要再链接一份 librime。实测鼠须管 1.1.2（librime 1.16.0）可行。

## 构建

```sh
# 取 librime 源码（只要头文件，浅克隆即可）
git clone --depth 1 --branch 1.16.0 \
  --filter=blob:none --sparse https://github.com/rime/librime /tmp/librime
git -C /tmp/librime sparse-checkout set src

# 取 Lua 头文件（用户目录加载版需要，5.4 与 librime-lua 一致）
curl -sL https://www.lua.org/ftp/lua-5.4.6.tar.gz | tar xz -C /tmp

cmake -G Ninja -S native -B /tmp/tiger-native \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_OSX_ARCHITECTURES='arm64;x86_64' \
  -DRIME_SRC=/tmp/librime \
  -DRIME_LIBRARY="/Library/Input Methods/Squirrel.app/Contents/Frameworks/librime.1.dylib" \
  -DTIGER_RIME_MINOR=16 \
  -DTIGER_LUA_HEADERS=/tmp/lua-5.4.6/src
cmake --build /tmp/tiger-native -j
```

产物：

```
/tmp/tiger-native/rime-plugins/librime-tiger-native.dylib   应用包插件
/tmp/tiger-native/user/libtiger-native.dylib                用户目录加载版
/tmp/tiger-native/tiger-host                                验证宿主
```

用户目录加载器从动态库文件名推断 `TIGER_RIME_MAJOR`，构建时还必须显式指定
`TIGER_RIME_MINOR`。运行时若 `get_version()` 返回的主版本或次版本不匹配，
加载器拒绝注册，方案自动回退 Lua。只构建应用包插件和 `tiger-host` 时，
可省略 `TIGER_LUA_HEADERS` 和 `TIGER_RIME_MINOR`。

## 安装（用户目录加载版）

```sh
python3 native/install.py --user-dir ~/Library/Rime \
  --source /tmp/tiger-native/user/libtiger-native.dylib
"/Library/Input Methods/Squirrel.app/Contents/MacOS/rime_deployer" \
  --build ~/Library/Rime \
  "/Library/Input Methods/Squirrel.app/Contents/SharedSupport"
killall Squirrel; open -a "/Library/Input Methods/Squirrel.app"
```

`install.py` 核对插件的大小、SHA-256、文件类型、归属和权限。同版重装会保留符合条件的原文件，
避免让 macOS 重新加载一份相同的插件。内容或权限变化时，脚本在同目录暂存后原子替换，保护已映射的签名页。
安装器不复制或改写 `models/sentence-fivegram-mobile.bin`。完整方案的更新由各自的更新程序负责。

脚本在 `rime.lua` 顶部插入受保护的加载块。若文件带有 UTF-8 BOM，加载块会放在 BOM 之后。
脚本沿用原有换行。重复执行会更新加载块和缺失接线，不会增加副本。
`--remove` 移除由脚本管理的内容、词典指纹和方案模块缓存，保留其他用户补丁。
`--status` 显示源配置中的组件接线及已生成的缓存文件数。文件数不代表运行时命中次数。

安装器会把下面的组件加入 `tiger_sentence.custom.yaml`。发行包自带的
`patch: {}` 会展开为多行。已有多行补丁时只补缺少的组件，沿用用户的缩进。
非空行内映射、重复的顶层 `patch` 或其他组件占用同一补丁键时，安装器在写入前报错。

```yaml
patch:
  "engine/translators/@before 1": tiger_native_translator
  "engine/processors/@before 4": tiger_native_processor
```

### Lua 预编译缓存

macOS 用户目录版插件通过 librime 版本检查后，由宿主 Lua 5.4 在首次 `require` 时生成缓存。
安装器列出 41 个项目模块，仅缓存实际用到的模块。预加载模块保持优先，搜索路径改变时沿用原来的查找方式。
`loadfile` 和 `dofile` 保留原行为。用户统计存档、自学习记录和其他个人脚本不在缓存名单内。

- 缓存目录为 `build/.tiger-native-lua/`，权限为 `0700`。每个模块单独写入权限为 `0600` 的临时文件，再原子替换。
- 读取前用 HMAC-SHA256 校验宿主 Lua 动态库的 UUID、源码路径、源码全文和字节码。即使文件大小和时间戳都没变，修改源码后也会重建对应模块。保留源码调试位置及 UTF-8 文件头处理。
- 本机当前用户的随机密钥保存在 `getconf DARWIN_USER_CACHE_DIR` 对应目录的 `tiger-native-lua-v1.key`，由同一用户的多个 Rime 目录共用。卸载时保留密钥。系统清理密钥后会自动重新生成，旧缓存随之失效。
- 缓存损坏、架构或 Lua 运行库改变时从源码重新编译。缓存目录权限不合要求、密钥不可用或写入失败时仍可从源码启动。
- 需要单独排查时，给启动的宿主进程设置 `TIGER_DISABLE_LUA_CACHE=1`。恢复时取消该变量。此开关保留原生解码，基准脚本可用 `--no-lua-cache` 仅对回放生效。

### 构建 Claw 版（支持提前上屏 + 个人词库）

如果本机有虎鹅 `tigerclaw` 引擎源码（`plugin/tigerclaw/src/main/cpp/engine`），
在 CMake 里追加 `-DTIGCITR_ENGINE=<路径>` 即可编出完整版：

```sh
cmake -G Ninja -S native -B /tmp/tiger-native-claw \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_OSX_ARCHITECTURES='arm64;x86_64' \
  -DRIME_SRC=/tmp/librime \
  -DRIME_LIBRARY="/Library/Input Methods/Squirrel.app/Contents/Frameworks/librime.1.dylib" \
  -DTIGER_RIME_MINOR=16 \
  -DTIGER_LUA_HEADERS=/tmp/lua-5.4.6/src \
  -DTIGCITR_ENGINE=/tmp/tigcitr-ref/plugin/tigerclaw/src/main/cpp/engine
cmake --build /tmp/tiger-native-claw -j
```

正式工程和 `tools/fivegram` 通过 `cmake/claw_sources.cmake` 在构建目录生成适配副本。
其中包括给 `SentenceNgram.h` 的两个虚函数补齐 `override`。Tigcitr 源码目录保持原样。
用 AppleClang 检查警告时，可在上面的配置命令中追加
`-Werror=author -Werror=policy -Werror=deprecated -DCMAKE_CXX_FLAGS=-Werror`。

安装时指定 `--source`，`install.py` 会自动调用同构建目录的 `claw-import` 生成
`claw.tcd` 和 `claw-extra.tcd`。生成词典后按上面的步骤重新部署。

首次升级会在临时目录编译整组词典，包括有完整生僻字索引时的 `claw-full.tcd`。
全部生成成功后，安装器逐个比对内容，只替换有差异或需要修复的文件。预编译词典同样按内容复用。
`build/.tiger-native-dicts.json` 记录源码表、补充词表、生僻字索引、编译工具和输出词典的 SHA-256。
后续重装校验通过就跳过编译。只改时间戳不会触发重编译，指纹缺失时自动重新核对并生成。

```sh
python3 native/install.py \
  --user-dir ~/Library/Rime \
  --source /tmp/tiger-native-claw/user/libtiger-native.dylib
```

Claw 版原生支持「提前上屏（直接上屏到文档）」、个人词库/自学习（通过
`tiger_claw_snapshot` 自动同步）以及**全字集**（`claw-import` 会把
`models/tiger_rare.*` 合并编入 `claw-full.tcd`，常用字集零开销）；仅「提前上屏至编码」、
繁体提前上屏以及 `s` 引导数字等特殊路径回退到 Lua。

「提前上屏至编码」回删到只剩暂存文字时，内部标记 `~` 会同时带有编码和标点标签。
此时整句翻译器保留可编辑的中文前缀，空格提交剩余文字。普通波浪号仍走标点菜单。
没有暂存文字时，`rime.lua` 中的 `tags_match` 会跳过缓冲滤镜，Lua 和原生输入均受益。

末尾回删支持「回删编码」「回删整字」「先编码后整字」。第三种模式在连续退格时，
先逐键删完首次退格时的末段，再逐段删除。补码或切换回删模式会重新计数。
三档纠错均可搭配直接提前上屏。开启纠错后禁止空码顶屏，纠错首选或搜索预算
不足时清空提前上屏证据，避免错码导致提前提交。光标在编码中间时沿用原编辑路径。

用户目录插件还通过 `tiger_native_query` 提供反查与混输解码。更新插件时一并更新
`lua/tiger_sentence.lua`、`lua/tiger_sentence_pinyin.lua`、`lua/tiger_mixed.lua`、`lua/reverse_freq.lua` 和 `lua/tiger_sentence_proc_dispatch.lua`。
虎整句打开「原生整句」后，全拼和四种双拼共用 C++ 拼音索引及五阶评分，
混输另用独立的 C++ 虎码词库和临时拼音词条。C++ 负责键位转换、双向混输分段、
拼音词块构建、短输入调频排序和计数。小鹤和自然码优先精确查专用索引。
C++ 还处理尾部选重键、双拼候选字数限制、提交判断和调频文件读写。
微软和搜狗双拼保留分号键义。macOS 使用同目录临时文件原子替换，Windows 沿用 Lua 写入。
更新 `lua/tiger_mixed.lua` 和 `lua/tiger_sentence_pinyin.lua` 后，C++ 统计双拼分组，
通过 librime-lua 提供的 Candidate 接口按需构造反查和混输候选，写入预编辑文本，
并为反查拼接纠错和自造词注释。C++ 借助 Lua 协程续调逐条调用 yield。
构造失败时从当前候选恢复旧路径，跳过已输出的候选。同步更新 `lua/reverse_freq.lua`
后，原生提交回调在读取提交文本前清除待处理记录，防止重复通知造成重复计数。
Lua 处理器在 init 和 fini 中调用 C++ 连接、断开提交监听。原生回调负责判断是否
记录、更新共享计数和保存文件。原生保存失败时仅调用 Lua 写入，避免重复计数。
标记配置及用户词查询仍通过 Lua 获取。旧插件使用原有路径。
新旧路径共用 `reverse_freq.txt`，切换时无需迁移。关闭拼音模型时反查解码走 Lua，个人快照同步失败、
插件缺失或原生解码异常时也会使用 Lua。回放工具的第三列用 `pinyin` 和 `mixed`
标识对应的原生调用，单独的反引号仍由 Lua 提供符号候选。

接线并重新部署后，在方案菜单打开「原生整句」选项（`tiger_native`，默认关）。

安装和卸载时，脚本会避开 librime 记录的整秒时间戳，重新部署即可更新
`build/tiger_sentence.schema.yaml`。如果旧版安装后源配置已有两个组件，
编译产物却缺少处理器，使用新版脚本重装再部署即可修复。无需清空 `build/`。

## 回退保证

| 情况 | 结果 |
|---|---|
| 没装插件 | 全部走 Lua |
| 插件文件损坏 | `loadlib` 失败，全部走 Lua |
| 架构不匹配 | `loadlib` 失败，全部走 Lua |
| librime 版本不符 | 拒绝注册，全部走 Lua |
| 方案没加组件 | 组件不存在，librime 跳过，全部走 Lua |
| 可解码的虎码格式但无候选 | 保留空菜单 |
| 虎码主翻译器解码抛异常 | 本会话停用原生 |
| 反查或混输原生查询抛异常 | 释放当前线程的拼音和混输查询缓存，交给 Lua 处理，下次查询可重试 |

缺插件、损坏插件、架构不符和 ABI minor 不符都由隔离用户目录回归实测回退，并
检查路由为 Lua、候选与基准一致。

### Claw 的个人词与学习

原生虎码和混输共用个人快照，包含自造词、降权标记和当前模式的学习记录。
混输会检查临时码与个人词的冲突，按真实分段计算学习分，重叠片段只取最佳组合。
纯拼音继续使用独立的反查调频。

默认 Tab 在不超过 10 项的原生虎码菜单内由 Claw 处理。预编辑随当前候选切换分段，
单候选或循环回到首项后继续输入时不会锁定首项。数字、分号等选重键也会更新提前上屏判断。
确认上屏时，Claw 生成学习事件，Lua 沿用原格式写入 `自学习-tiger_sentence.txt`。取消选择不写入。
macOS 的两种原生插件可直接用 `F_OFD_SETLK` 锁定原来的 `自学习锁-tiger_sentence.userdb/LOCK`。
旧插件或不支持该锁的系统仍通过 LevelDB 加锁。锁被占用时拒绝写入，防止与旧进程同时修改学习记录。
长菜单和启用首次 Tab 选首项的配置沿用 Lua 选词逻辑。混输使用已有学习分，
不会将拼音临时码写入虎码学习文件。

Claw 用 C++ 计算原有的 16 位学习规则标识。旧插件缺少入口、调用报错或返回格式异常时，
Lua 沿用原算法。已有学习记录无需迁移。

## 独立版的限制

独立版的普通虎码解码需要关闭「提前上屏」并打开「原生整句」。
启用提前上屏、个人词库、全字集或纠错时，普通虎码由 Lua 处理，Tab 选词也交给 Lua。
拼音反查与虎拼混输有各自的原生入口。

## 性能

### 数字引导与辅助功能

原生模式下输入 `s` 后接数字或小数点时，原生处理器直接追加与退格，原生翻译器负责对应虎码候选
（如 `s1` → 「说」），并通过 `_tiger_native_sentence_done` 通知 Lua 跳过 `tiger_sentence.translator`，
仅由 `number` 翻译器补全中文大写与金额候选，避免把约 9 MB 的 Lua 码表载入堆内存。

2026-12-23 在 M1 Pro 上用部署前后的鼠须管正式配置副本交替回放 36 轮：
首次 `s1` 从 81.62 降至 0.42 ms，24 键数字大写合计从 117.39 降至 11.58 ms；
同一进程内紧接数字输入的快符、计算器、日期等辅助按键均值从 1.606 降至 0.247 ms/键，
宿主峰值减少约 21.6 MiB。详见[数字引导与辅助功能实测](../docs/数字引导与辅助功能实测-20261223.md)。

### 跨会话与混输资源共享

Claw 与原生反查/混输在线程内按文件身份（设备号、inode、大小与时间戳）共享只读五阶模型、词库、
补充词表、词先验与 PCOD 码表索引。每个会话仍持有独立的解码器、五阶打分缓存、束搜索缓存和个人词层，
互不干扰。资源文件发生原子替换或更新后，下一次打开按新文件身份重建。

2026-12-23 在 M1 Pro 上用部署前后的鼠须管正式配置副本交替回放 36 轮：
同进程重建会话后的首键中位数在常用字集从 5.12 降至 0.41 ms（全字集 7.69 → 0.22 ms），
并存第二会话首键从 1.17 降至 0.24 ms；虎码接小鹤混输首次反引号从 13.86 降至 4.99 ms；
反查与混输交替使用时宿主峰值减少约 7.4 MiB，单会话常规长句输入基本持平。
详见[跨会话与混输资源共享实测](../docs/跨会话共享资源实测-20261223.md)。

### 拼音反查首字母

macOS 上，原生反查和混输以只读方式映射 PCOD 码表的 `.idx`、`.dat` 和 `.pool`，按需取出候选。
首次打开文件时用 `mincore` 检查首页。首页未驻留时，用 `F_RDADVISE` 提示系统预读该文件的前 4 MiB 以内。
此时系统仍可能读入整个小文件。映射需要 `MAP_RESILIENT_MEDIA` 支持，无法映射时自动整读。
进程启动前设置 `TIGER_DISABLE_INDEX_MMAP=1` 也可强制整读。现有索引格式不变，无需重新生成。

更新索引时先写好临时文件，再原子替换并重新部署。已打开的文件继续使用原来的内容。
实际查表时会校验访问范围、文件大小和修改时间。发现截断等异常就放弃本次原生结果。
已缓存的结果可能保留到重载，损坏的文件仍需修复。

2026-12-23 在 M1 Pro 上分别用部署前后的鼠须管配置副本回放小鹤双拼，每组每版各 48 轮。
复用索引时，反引号后的首字母从 8.24 降至 3.12 ms，35 键合计从 23.58 降至 17.36 ms，
宿主峰值从 35.75 降至 26.83 MiB。每轮更换六个索引文件时，35 键合计从 30.08 降至 18.27 ms。
连续查询不同编码时，后续按键均值略有上升。详见[拼音反查索引实测](../docs/拼音反查索引实测-20261223.md)。

### 同版重装和日常重启

2026-12-23 在 M1 Pro 上交替回放正式配置副本。同版重装后，部署完成至启动新进程并拿到首个结果的中位数
从 189.60 降到 43.83 ms。计入安装和重新部署，合计从 368.28 降到 277.60 ms。
单独对比同一新版插件，关闭缓存、首次生成、命中缓存时，启动至首个结果分别为 39.29、46.99、32.85 ms。
各组单独计时，首次安装或文件全部更换时仍需加载新文件。详见[同版重装与 Lua 缓存实测](../docs/同版重装与Lua缓存实测-20261223.md)。

### 冷启动和首键

常用字表推迟到首次判断字集时解析，三方案遇到 `/` 或 `N` 引导的输入才加载历法模块。
输入统计仅在新建、迁移、修正存档或设备类型变化时立即保存，原有定时和退出保存逻辑保持不变。
macOS 上的 Claw 会先检查每阶模型的桶目录边界，再用 `mincore` 检查首个非空桶的索引页。
若该页尚未驻留，则用 `F_RDADVISE` 提示系统预读该阶的稀疏索引，每阶最多 2 MiB。
预读不涉及压缩数据块，仍逐条校验索引。CMake 只适配构建目录中的 TigerClaw 副本。

2026-12-23 用鼠须管正式配置的隔离副本复测。常用字集保留文件缓存时，
启动新进程至返回首个结果的中位数从 61.43 降到 36.67 ms，首键处理从 20.48 降到 6.91 ms。
每轮换用新文件副本时，两项分别从 373.84 降到 279.71 ms、从 145.81 降到 57.57 ms。
详见[冷启动与首键实测](../docs/冷启动与首键实测-20261223.md)中的计时范围、热态波动和长回放。

### 上一轮词库和纠错切换优化

Claw 初始化词库时，每种码长找到一条可用记录后跳过同长度的重复可用性检查。
切换纠错档位时，同一会话复用当前字集的词库和模型映射，重建解码器及查询缓存。
切换字集时只保留新字集的词库。个人词变化时更新个人词层。

2026-12-23 在 Apple M1 Pro 上用鼠须管 1.1.2 自带的 librime 1.16.0 回放。
同一宿主交替加载改动前后的插件和对应 Lua 文件，各跑七轮，下表取各轮中位数。
每轮启动新进程，使用临时用户目录、真实五阶模型和 `tools/fivegram/cases.lua`
的八句最短码。首遍 111 键预热，后两遍 222 键统计热态耗时。

| 场景 | 首键 ms | 热态均值 ms/键 | 热态 P95 ms/键 | 宿主峰值 MiB |
|---|---:|---:|---:|---:|
| Claw 常用字集 | 30.64 → 21.86 | 0.262 → 0.067 | 0.389 → 0.151 | 50.4 → 51.3 |
| Claw 直接提前上屏 | 33.32 → 23.10 | 0.285 → 0.087 | 0.441 → 0.194 | 50.4 → 52.1 |
| Claw 全字集 | 37.50 → 27.45 | 0.426 → 0.214 | 0.879 → 0.607 | 71.8 → 73.7 |
| 关闭原生整句，走 Lua | 92.21 → 91.60 | 2.714 → 1.715 | 3.915 → 2.580 | 36.1 → 35.6 |

另测切换设置后输入 `zhhmn` 的第一键。常用字集循环切换关、弱、中、强四档纠错，
平均耗时从 9.24 ms 降至 0.21 ms，峰值从 65.0 MiB 降至 42.6 MiB。
常用与全字集交替切换时，平均耗时从 11.39 ms 降至 4.14 ms，峰值从 82.2 MiB 降至 61.4 MiB。
两组均预热一轮，统计后三轮。计时使用单调时钟，包含 `process_key` 和 `get_context`，
不含设置切换、窗口绘制或应用端延迟。首键测试保留系统文件缓存。

### 本地复测

在仓库根目录用当前构建复测。脚本使用干净的临时用户目录，默认选全拼，校验每键处理路径和各轮候选的一致性。
「启动总计」从宿主 `main` 入口算到首个 `get_context` 返回，不含进程创建和读回结果的时间。
默认复用文件并先预热一轮。`--no-lua-cache` 仅关闭回放进程的预编译缓存。
加上 `--fresh-files` 会在计时前为每轮创建新的 APFS 副本，此时启用缓存的组需要重新生成字节码。
`--pinyin` 单独测小鹤双拼反查，先复用文件再每轮更换全拼和小鹤的六个索引文件。
它分别统计反引号、首字母、前五键、后 30 键、35 键合计、第 3 至 35 键的 P95 和宿主峰值。
`--sessions` 单独测同进程重建/并存会话及虎码、混输与反查交替场景。

```sh
python3 native/bench_userdir.py /tmp/tiger-native-claw --rounds 7
python3 native/bench_userdir.py /tmp/tiger-native-claw --rounds 7 --no-lua-cache
python3 native/bench_userdir.py /tmp/tiger-native-claw --rounds 7 --fresh-files
python3 native/bench_userdir.py /tmp/tiger-native-claw --pinyin --rounds 7
python3 native/bench_userdir.py /tmp/tiger-native-claw --sessions --rounds 7
```

## 测试

```sh
python3 native/test_userdir.py /tmp/tiger-native   # 安装/接线/加载/回退/移除
python3 native/test_parity.py  /tmp/tiger-native   # 逐键路由和候选对照
python3 tools/fivegram/test_host.py /tmp/tiger-native  # 独立版应用包插件宿主回归

# 构建了 Claw 版时，另跑下面两项
python3 native/test_userdir.py /tmp/tiger-native-claw
python3 native/test_parity.py  /tmp/tiger-native-claw
```

三项测试都在临时用户目录中运行。`test_userdir.py` 会检查实际部署的组件和分页，
并按构建后端检查提前上屏、暂存回删、滤镜短路、个人词库和回退行为。
两版均检查原生锁与旧版 LevelDB 锁的双向互斥及释放。
拼音索引测试对照映射和整读的候选与处理路径，覆盖缺失回退、损坏头部、越界、空词池、
原子替换，以及同进程内截断后拒绝查询和修复后重试。
还会核对同版重装的文件身份、差异插件的原子替换、模型保留，以及 Lua 缓存命中、等长源码变更、
缓存损坏、权限异常、并发加载、停用和卸载。Claw 另测词典复用、内容变更与损坏修复。
Claw 还检查模型末桶越界、损坏索引回退、单会话切换字集及纠错、学习规则标识与旧算法一致。构建目录的 `user/` 中有
`libtiger-native-x86_64.dylib` 和 `libtiger-native-rime17.dylib` 时，还会在
arm64、librime 1.16 宿主上验证架构和版本不匹配时的回退。

`test_parity.py` 的 33 组共 171 键，覆盖 Tab、选重、回删、空码、数字大写（含小数与回删回虎码）、
计算器改码、快符、造词、反查和混输。每键检查实际路由、预编辑、候选顺序、注释及
上屏文本。宿主报告 Lua 执行错误时，即使最后一键结果正确也会判为失败。

## 文件

| 文件 | 内容 |
|---|---|
| `src/reader.hpp` | TCSKNM03 v2 Q8 只读 mmap 读取器，无外部依赖 |
| `src/core.hpp` | 束搜索与打分核心 |
| `src/engine.cpp` | 独立解码器：码表、字频、词先验、候选组装 |
| `src/processor.hpp` | 按键处理器与 Lua 分发适配 |
| `src/translator.cpp` | 翻译器组件与模块注册 |
| `src/loader.cpp` | 用户目录加载入口，含 ABI 守卫 |
| `src/lua_cache.hpp` | macOS 宿主 Lua 5.4 源码编译、缓存校验及回退 |
| `src/learning_lock.hpp` | macOS 自学习文件锁 |
| `src/index_prefetch.hpp` | macOS Claw 五阶模型稀疏索引预读 |
| `src/index_file.hpp` | PCOD 索引只读映射、预读、变更检测与整读回退 |
| `src/host.cpp` | 验证宿主（不参与分发） |
| `install.py` | 用户目录安装/移除/状态 |
| `test_userdir.py` | 加载与回退测试 |
| `test_parity.py` | 原生/Lua 一致性测试 |
| `bench_userdir.py` | 临时用户目录下的原生按键耗时和峰值内存基准 |

Windows 的前端目前不支持外部插件（librime 的 `plugins_module.cc` 里
`_WIN32` 分支直接返回空路径），因此用户目录加载器目前只实现并验证了 macOS `.dylib` 路径。Linux 可构建应用包模块，但不能使用这里的 `install.py` 用户目录安装流程。
