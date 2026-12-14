# 有界并行搜索与库级性能验收

本轮实现有界 `parallel.searchPaths`、逐工作者资源复用与协作取消，并将 CLI 的串行和并行单文件生命周期统一。工作调度复用 Zig 0.16 `std.Io.Group`，字面量过滤复用 `regexz` 的预编译过滤器，编码与 Unicode 数据继续复用 `icuz`。新增模块仅承担搜索调度、取消、结果和文件块输出的语义。

整体功能与性能目标仍进行中。下列结果对应本机、所列生成语料和构建；动态并行文件发现、真实源码/日志、冷缓存、其他架构和更广的正则组合仍需完成。

## 冻结版本与复现

- 基础提交：`9942401bab32f306fe8f4d7b7414b2e087fbc875`；本轮源码通过逐文件 SHA-256 绑定。
- 源码集合 SHA-256：`de822b44beb6f85a93555b3ca8df303767de02c5f0b762af2d9bfda416a18e5c`，覆盖 `build.zig`、`build.zig.zon`、全部 Zig 源码和验证/参考程序源码。
- Zig：0.16.0，ReleaseFast，native CPU；所有 Zig/Cargo 构建均单独串行执行，`-j1`。
- ripgrep：16.0.0，参考源码提交 `3e85c6c148fdce38a99ceeb9d2780dc7b03b4a4f`。
- `regexz`：`5673dbf2b4b88e44f6ba5b05543e760d695fcc91`；`icuz`：`a47e38573cbc4e59eea13c6a4f5a63c5e119cc92`；验收时二者工作区均无修改。
- [源码和报告清单](parallel-source-manifest.json) 包含所有源码、二进制、最终报告及构建日志的哈希。报告开始和结束时的二进制哈希一致，验收后再次核对了源码和文件哈希。

CLI SHA-256：`29a026f98278483465777044e3fd1af61c4f2cb031b6dd5d7b96e0d2c01feca3`。
库基准 SHA-256：`7a88eb1840f03be3ee24fceea9a209ec280c3a621b6d4a63634b4f35af6573ee`。

## 功能与资源门禁

| 门禁 | 结果 | 证据 |
| --- | --- | --- |
| Debug 全量库测试 | 228/228 | [日志](parallel-debug-tests.log) |
| ReleaseFast 全量库测试 | 228/228 | [日志](parallel-release-tests.log) |
| ReleaseFast CLI 测试 | 6/6 | [日志](parallel-release-cli.log) |
| 最终 CLI / 库基准构建 | 成功 | [CLI](parallel-release-build.log)、[库基准](library-build.log) |
| 对 rg 的完整串行差分 | 2093/2093 | [报告](parallel-serial-differential.json) |
| 对 rg 的并行差分 | 1056/1056 | [报告](parallel-differential.json) |
| 扩展并行工具的 rg 对照自检 | 1056/1056 | [报告](parallel-reference-selfcheck.json) |
| 非法字节与编码差分 | 900/900 | [报告](parallel-encoding-fuzz.json) |
| ASCII / UTF-16 LE / BE 流式内存与提前退出 | 15/15 | [报告](parallel-stream-memory.json) |

串行套件保留 1693 个确定性案例和 200 个旧随机案例，增加 200 个多模式随机案例。新增检查覆盖模式顺序、缺失首模式、Unicode 折叠、非法邻接字节、词和整行边界、空匹配、上下文与只输出匹配片段。

并行矩阵为 66 个语义案例 × `-j1/2/4/0` × `--sort=path/none` × 两次重复。排序模式逐字节比较；未排序模式允许整文件块换序，要求文件内记录、替换续行、JSON 事件与上下文完整。大文件的普通、替换和 JSON 输出超过 256 KiB，验证从缓存转为持锁流式输出后的文件块原子性。关闭 stdout 的案例单独比较退出码和诊断，保留串行、并行及统计尾部的不同规则。

库测试包括：原子领取只执行一次、工作者资源复用、启动失败串行回退、路径错误后继续、stdin 独占、取消与 join、非线程安全分配器、全部初始化分配失败，以及真实文件/映射的取消。有限输入上限恰好 EOF 时成功，超过上限需额外探测并报错，避免静默截断。

流式门禁每个有限输入约 256 MiB，显式 RSS 预算为 64 MiB；本轮 zgrep 最大子进程 RSS 为 22.12 MiB。quiet/max-count 和无限慢管道案例均在生产者 EOF 前退出，生产线程已 join，未超时。此证据限定于生成的短记录及所测模式；长行和跨行搜索按其最长活跃记录或完整输入范围占用内存。该门禁没有施加地址空间限制。

## 纯搜索库级基准

[完整原始报告](library-benchmark.json)；[构建与运行方法](../library-benchmark.md)。

Zig 与 Rust 都预读同一 32 MiB 文件、预编译模式并进行一次不计时预热，只测进程内搜索。Rust 通过路径依赖使用参考源码的 `grep-matcher`、`grep-regex`、`grep-searcher`，无打印器，使用相同计数工作量；锁文件检查全部传递包的版本、来源和校验和，native 构建及源码指纹保留在[参考构建报告](library-reference-build.json)。

两者固定在 CPU 4，每种模式五次交替进程运行、每次七个内部样本。每一次搜索都与独立 Python 生成语料 oracle 的匹配行数/出现次数核对。表中为所有内部样本的中位数；加速比为 Rust / zgrep。

| 模式 | zgrep 毫秒 | ripgrep 库毫秒 | 加速比 |
| --- | ---: | ---: | ---: |
| literal-rare | 1.565 | 1.952 | 1.248× |
| literal-dense | 8.232 | 13.011 | 1.581× |
| literal-absent | 0.872 | 1.425 | 1.635× |
| literal-multi | 7.168 | 18.573 | 2.591× |
| multi-absent-first | 2.044 | 3.040 | 1.487× |
| regex-dense | 16.634 | 25.380 | 1.526× |
| unicode-literal | 3.704 | 7.697 | 2.078× |
| unicode-regex | 4.850 | 12.905 | 2.661× |
| unicode-fold | 27.883 | 61.358 | 2.201× |

最终九项均领先 1.25–2.66 倍。候选缓存只存在于一次不可变输入中；独立 `Matcher.find` 和捕获查询保持独立调用语义。单字面量的行内计数限制在当前行，无输出、无匹配限额的非空候选统计合并为一次扫描。Unicode 词匹配拒绝非法邻接 scalar；字节 atom 的内部标记按生成来源识别，避免与自然 PUA 字符相撞。

## 端到端并行 CLI 基准

[完整原始报告](parallel-benchmark.json)；[方法与参考行为](../parallel-reference.md)。

五种场景共 124 MiB，子进程固定在 CPU 4、5、6、7。各线程请求七次计时，轮换 rg-jN、zgrep-jN 与 zgrep-j1，自身串行基线同样保留。所有预热与计时均校验完整逐文件计数和退出码；时间包含启动、读取、搜索和计数输出，页缓存为暖。表中为 rg-jN / zgrep-jN 的中位数加速比。

| 场景 | j1 | j2 | j4 | j0 |
| --- | ---: | ---: | ---: | ---: |
| many-small | 1.236× | 1.767× | 1.783× | 1.953× |
| many-large | 1.062× | 1.234× | 1.335× | 1.419× |
| regex | 1.298× | 1.311× | 1.732× | 1.651× |
| utf16-encoding | 1.463× | 1.499× | 1.533× | 1.552× |
| uneven | 1.174× | 1.479× | 1.594× | 1.659× |

最终二十项均领先 1.06–1.95 倍。UTF-16 的稀疏非 ASCII 窗口先批量处理 ASCII 前缀，保留代理项、非法输入、奇数字节和分块语义；此次 UTF-16 四项领先约 1.46–1.55 倍。

## 保留的负结果与边界

- [并行初测](parallel-benchmark-initial.json)：UTF-16 比 rg 慢约 33–57%，最终相同完整语料复测已领先。
- [库初测](library-benchmark-initial.json)：九项中五项落后；[第二次](library-benchmark-second.json)、[第三次](library-benchmark-third.json)、[第四次](library-benchmark-fourth.json)保留优化及回退的完整样本。
- [密集修正前](library-benchmark-before-dense.json)保留约 8% 的密集字面量落后；[融合前](library-benchmark-before-fusion.json)仍约持平；最终融合计数领先 1.58 倍。
- [缺失首模式的早期见证](multi-literal-witness-before.json)暴露后缀重复扫描随输入快速增长的问题；完整九项中的 `multi-absent-first` 保持原模式顺序和完整 ASCII 语料，最终领先约 1.49 倍。
- [受编译争用影响的 UTF-16 测量](parallel-utf16-contended.json)明确 `timing_valid=false`，其时延不用于性能结论。

这些矩阵没有覆盖所有正则、真实项目、冷缓存、输出密集大规模打印或其他机器。共享主机负载和完整样本已保留。文件发现目前仍由 `walk.collect` 先完成，动态并行遍历、跨工作者共享编译资源、持久工作池及其他平台属于后续目标。
