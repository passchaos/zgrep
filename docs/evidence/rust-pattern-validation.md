# Rust 正则、模式来源和搜索上下文验收

本轮以本机源码构建的 ripgrep 16.0.0（3e85c6c148）为参考，补齐局部字节正则与 Unicode 外层词匹配、Rust flags 和源语法、模式文件与 stdin 的有序收集，以及搜索器和打印器的匹配上下文。

新增功能前检查了同级库。匹配继续使用 `../regexz`，编码与 Unicode 数据继续使用 `../icuz`，文件身份继续使用 `../fsz`。regexz 的 parser 没有公开关闭 PCRE 扩展的选项，因此 zgrep 的 `rust_syntax` 只检查源语法边界和 scalar，完整解析仍由 regexz 完成。共享 VM 的空重复进度与 lookbehind 扫描问题在 regexz 修复，复用现有隐藏槽、save/trail、compiled instructions 和 workspace 生命周期。

## 模式来源

CLI 按 argv 顺序展开 `-e`、`-f` 和 `-f -`，保留文件内顺序以及首次重复。晚出现的显式来源使所有 positional 参数成为搜索路径。模式文件逐行验证 UTF-8，保留 BOM、空行、无终止 LF 的 CR，只删除 LF 前的一个 CR。stdin 被消费后默认搜索 cwd；重复消费和同时搜索 stdin 返回 2。`--files` 跳过来源读取，`-m0` 仍读取与校验来源并检查冲突。模式加载失败保持原借用参数，不留下已释放缓冲区的切片。

## 正则与输出

字节模式的 Unicode 词检查保留 RG 的最多四字节反向解码行为；有效 scalar 后的 continuation 后缀按参考处理。检查位于 VM 内，同一起点的 alternative 和 lazy quantifier 可以继续重试。ASCII 边界按相邻字节处理。Rust `R/u/i/s/m/x` scope、ASCII POSIX 类及字节类的先折叠后取补集保持相应语义；原始 PCRE 扩展返回 InvalidRegex。

源 text/line anchor 和 whole-line 包装决定跨行分派，生成的 word guards 不计为源 anchor。普通搜索区分快速 confirmed suffix 与 candidate/slow 独立行复核。事件携带借用的源 buffer 和行起点；printer 从完整 prefix 重新查找并转换行内坐标，保持 JSON、捕获与替换的原始偏移。完整 CRLF 的 slow selection、孤立 LF、裸 CR、physical EOF 的行选择与打印空匹配分别处理。Summary 计数复用现有 quiet JSON 枚举并执行至少一次的选中行回退，纯消费的普通行计数继续走融合路径。

编译后的正文字符类剥离 line terminator，合法 class union 的禁用分支用空 consume 表达；lookaround 和扫描 prefix 保留原语义。变更字符集或指令时清除派生 accelerator 缓存。必要的 ASCII 起点 guard 在昂贵词检查前拒绝不可能的起点，不增加预算。

## 共享 regexz

extended nullable 无限重复保存隐藏起点，同偏移走出口，保留捕获与 body 的回退分支。同优先级的单原子嵌套重复在确定无副作用时合并。最终指令图给有限 lookbehind 求最大字节宽度，扫描下界保留 UTF-8 候选对齐；未知宽度、控制副作用和 non-atomic partial 查询保留原扫描。前邻解码只读取查询位置前的最多四字节。

序列化格式 v5 保存空循环 guard，并读取 v4；宽度缓存从最终指令重新计算，无额外格式字段。Linux 有 runtime 验收，其他目标的编译不能代替 runtime 证据。

## 证据原则

前两轮和第三轮所有失败报告无损保留，以确定性 gzip 保存完整 JSON，清单记录原始和压缩 SHA256。参考自检使用独立双 RG 调用，不能代替实现验证。最终使用同一冻结源码与二进制检查完整退出码、bytes、JSON schema、捕获、替换及所有计数；只归一化 duration。

性能检查与构建分开，固定相同 CPU 与完整工作量，逐次验证计数和退出码，保存所有原始样本及负结果。基准结论限定于所列本机暖缓存工作量，完整目标继续保持 active。

## 功能门禁

全部重型构建串行 `-j1`。Zig 0.16.0，发布命令与纯搜索基准为 ReleaseFast native；计时不与构建同时进行。

| 门禁 | 结果 | 证据 |
| --- | --- | --- |
| zgrep Debug / ReleaseFast 库单测 | 各 322/322 | [Debug](rust-pattern-final-debug-tests.log) / [ReleaseFast](rust-pattern-final-release-tests.log) |
| zgrep Debug / ReleaseFast CLI 单测 | 各 24/24 | [Debug](rust-pattern-final-debug-cli.log) / [ReleaseFast](rust-pattern-final-release-cli.log) |
| regexz Debug / ReleaseFast 受影响模块 | 各 44/44 | [Debug](rust-pattern-final-regexz-debug.log) / [ReleaseFast](rust-pattern-final-regexz-release.log) |
| Rust regex 新矩阵 | 2096/2096 | [报告](rust-pattern-regex-final.json.gz) |
| 模式来源与 stdin | 244/244 | [报告](rust-pattern-patterns-final.json.gz) |
| 既有核心搜索矩阵 | 2093/2093 | [报告](rust-pattern-serial-final.json.gz) |
| 并行输出块与统计 | 1056/1056 | [报告](rust-pattern-parallel-final.json.gz) |
| 动态目录发现 | 2512/2512 | [报告](rust-pattern-dynamic-final.json.gz) |
| 编码与非法 bytes | 900/900 | [报告](rust-pattern-encoding-final.json.gz) |
| stdout 文件身份 | 536/536 | [报告](rust-pattern-stdout-final.json.gz) |

新正则矩阵含 526 个确定性有效案例、70 个无效模式和 1500 个 seed=20261215 的有界随机组合。动态目录矩阵覆盖 157 场景、4 个线程请求、2 个排序方式和2次重复，完整 count、JSON schema、顺序及 84352 项序列化字节校验通过。

初测正则 1802/2096、第二轮 2056/2096、第三轮 2093/2096 均保存；最后三项为 Summary 的重搜计数、EOF 行选择和 scoped Unicode boundary。模式初测236/240的四项stdin显示名差异及后续244项全通过报告也保存。原始失败不做 ignore 或 xfail。

旧性能基线从已验证的构建缓存复用：604d1c3，SHA256 `be7bc50f782d8a971832b30d608bc592ad9b1b704c45b2671900e910a26d10ce`，其68个源码文件与该提交逐一一致。参考为rg16.0.0，SHA256 `b34d842ed953e640337d17e5ab29530713d76cdc446172f311617e47beea720d`。

输入内存门禁覆盖 ASCII、UTF-16LE 与 UTF-16BE，各5项，共15/15；默认完整输入256MiB，包含有限流及慢无限流的quiet/max-count提前退出。[报告](rust-pattern-stream-final.json.gz)。Windows x86_64和macOS aarch64均编译链接通过，见[Windows](rust-pattern-cross-windows.log)和[macOS](rust-pattern-cross-macos.log)。

## 冻结来源

基础提交604d1c3；共享regexz修复提交18199be（已推送origin/main），主库核心提交4285f66、CLI与证据提交7767d2a；完整文件、依赖、原始/压缩报告和构建指纹见[清单](rust-pattern-source-manifest.json)。所有src/build/tool文件在门禁后保持一致。

- CLI：`8ecd5e0685a3b9e8ed648aced06bffa5eac787e0620d6555cc0bb300532ffda7`。
- library bench：`6b9f12f725efec775ab07d7d559c4c373100f829dc6f8cfa3801f8fe43a1f4dd`。
- zgrep源码集合：`9c7786434a1910dded62f759cc5a60b9a29f5b0e312348df4487d1ca149fda34`。
- regexz源码集合：`1243a0530cc00e9b43a61c1135ae55a007a9ac963bc35930d6d1cbab23e9ff11`。

## 纯搜索性能

[完整报告](rust-pattern-library-benchmark.json.gz)。CPU4，32MiB完整语料，每引擎5个进程×7次内层搜索，进程启动、预读和编译排除；每次核对独立Python oracle与退出码。Rust reference直接使用相同ripgrep源码的三个grep库，锁定依赖和native构建指纹。

| 模式 | RG / zgrep 中位数加速比 |
| --- | ---: |
| literal-rare | 1.500× |
| literal-dense | 1.602× |
| literal-absent | 1.485× |
| literal-multi | 2.702× |
| multi-absent-first | 1.460× |
| regex-dense | 1.551× |
| unicode-literal | 2.043× |
| unicode-regex | 2.668× |
| unicode-fold | 2.285× |

9/9正确且领先1.46–2.70倍；该报告只证明所列decoded-slice/count工作量。

## 目录端到端性能

[完整报告](rust-pattern-discovery-benchmark.json.gz)。CPU4–7，new/rg/604d1c3三个组按7次样本平衡轮换；五种完整目录工作量，含真实ripgrep crates与regexz源码，每次核对包含零值的完整逐文件计数和退出码。源码、语料与二进制起止hash保持一致。

| 场景 | j1 | j2 | j4 | j0 |
| --- | ---: | ---: | ---: | ---: |
| hierarchy-small | 1.412× | 1.677× | 1.807× | 1.673× |
| deep-chain | 2.151× | 2.164× | 1.979× | 1.905× |
| uneven-hierarchy | 1.333× | 1.497× | 1.553× | 1.486× |
| ripgrep-crates | 1.034× | 1.439× | 1.497× | 1.482× |
| regexz-src | 1.040× | 1.555× | 1.461× | 1.295× |

20/20计数正确并领先rg1.03–2.16倍。对604d1c3仍有14个负样本，慢0.015–12.697%；最大为regexz-src/j0。完整保留，不能将差异统一解释为噪声。

| 对604d1c3场景 | j1 | j2 | j4 | j0 |
| --- | ---: | ---: | ---: | ---: |
| hierarchy-small | 0.951× | 0.931× | 0.988× | 1.053× |
| deep-chain | 1.027× | 0.979× | 1.032× | 0.911× |
| uneven-hierarchy | 1.027× | 0.982× | 0.967× | 0.985× |
| ripgrep-crates | 0.996× | 0.943× | 1.016× | 0.997× |
| regexz-src | 1.000× | 1.036× | 0.999× | 0.887× |

## 后续

整体目标继续保持active。本轮解决并验证所列核心语义，下一步继续一般正则的大输入资源与性能、更多语法/ignore边界、规则密集工作量、冷缓存及其他平台runtime。对上一版的负样本需要后续独立分析，当前性能结论限定于本机暖缓存矩阵。

验收日志只规范化末尾空行；清单同时保留原始日志与入库日志的哈希。共享证据格式修正提交55deeff不改变源码或二进制。
