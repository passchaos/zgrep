# 原生正则、大输入与性能验收

本批实现基于 zgrep `c3ff86f` 与 regexz `55deeff`。最终 Linux 二进制 SHA-256 为 `77a45200b8cb406b71a662c8e4a1e8c64dc5bcc6577118a7c20cdeebc975f452`，RG16 `3e85c6c148fdce38a99ceeb9d2780dc7b03b4a4f` 为 `b34d842ed953e640337d17e5ab29530713d76cdc446172f311617e47beea720d`。[构建快照](native-regex-freeze-final.json.gz) 保留 zgrep/regexz/icuz/fsz 全部 src 与 build 文件的哈希；编译前后逐文件一致，验证和测量使用冻结源码与二进制。

## 实现与复用

Zgrep 复用 regexz 的解析器、UTF-8 set automaton、ordered Pike captures 和原生断言；新桥接只管理精确 source spans、Rust flags 与 CLI wrappers。原生程序统一逐字节推进，Unicode 原子仍要求完整合法 scalar；Pike 使用预分配 DFS frames，避免长 nullable 程序耗尽宿主栈。取消、deadline、captures、边界与序列化均有就近门禁。

UTF-8 lowering 共享相同 suffix transition lists，并缓存相同 Unicode range 内容；重复类不反复构造 trie。原生程序在展开前核算并保守计费最终 instructions/ranges，生成时继续检查。Zgrep 的 native 路径显式选择 100 MiB IR 字节预算及 2^20 instruction 数量保险，默认 regexz/普通路径维持原限制。该预算不代表总编译或 capture workspace 的内存上限，也不代表与 Rust 相同的接受边界。

两个普通正则路径的重复成本也被修复：成功合法 Pike fallback 在同一工作区保持，后续调用不再重复耗尽 VM 预算；lazy rune DFA 在 carried priority 不能胜过当前 accept 时停止，冷暖缓存共用 winner 规则。VM 执行预算保持原值。

## 功能门禁

共享 regexz Debug/ReleaseFast 各 503/503；共享 focused 88/88。Zgrep Debug/ReleaseFast 各 334/334 库与 27/27 CLI，focused 137/137；Linux ReleaseFast、Windows x86-64 GNU 与 macOS AArch64 编译链接通过。Runtime 证据为 Linux。

最终八套矩阵共 10033 项，零失败：

| 矩阵 | 通过 | 报告 |
| --- | --- | --- |
| regex | 2096/2096 | [完整报告](native-regex-regex-final.json.gz) |
| resources | 596/596 | [完整报告](native-regex-resources-final.json.gz) |
| serial | 2093/2093 | [完整报告](native-regex-serial-final.json.gz) |
| patterns | 244/244 | [完整报告](native-regex-patterns-final.json.gz) |
| encoding | 900/900 | [完整报告](native-regex-encoding-final.json.gz) |
| parallel | 1056/1056 | [完整报告](native-regex-parallel-final.json.gz) |
| stdout | 536/536 | [完整报告](native-regex-stdout-final.json.gz) |
| dynamic | 2512/2512 | [完整报告](native-regex-dynamic-final.json.gz) |

596 项大输入矩阵保留全部 1/4 MiB 输入、520 个完整计数扫描与 76 个额外输出探针。所有结果、退出码、counts、JSON、原始 bytes 和输入哈希均核验；未缩减输入、删模式或设置 xfail。动态目录还核验全部线程/排序/重复组合与 84352 项 JSON 字节检查。

## 初始失败保留

[旧版完整资源报告](native-regex-resources-before.json.gz)：596 项中 490 通过，72 项 RC2 错误与 34 项超时。Typed byte/word 模式被 VM 拒绝，普通 nullable fallback 与 lazy 连续 run 反复扫描。最终同一矩阵全部通过。

V1 同样通过 596 资源与其他端到端矩阵，但[完整 2096 正则](native-regex-differential-before-budget.json.gz)有两个合法重复 Unicode 程序超过 8192 instructions。修复采用明确 IR 字节预算、class cache 与成本预检查；原输入、两个失败报告和 V1 各端到端报告均保留，未将 V1 当最终验收。

## 性能与负结果

[九项库基准](native-regex-library-benchmark.json.gz)：固定 CPU4、32 MiB、每组五个进程、每进程七个内层样本，只测预读/预编译后的搜索。全部独立 counts 与 binary hashes 通过，九项均领先同一 ripgrep matcher/regex/searcher 源码的 Rust 参考，速度比 1.264–2.675×。

[40 项一般正则完整计数基准](native-regex-resource-benchmark.json.gz)：固定 CPU4、4 MiB、每组七样本，两组交替顺序；先完整验证全部 40 项，再计时。560 个 timed samples 的结果、退出码、oracle、binary/source/tool/input 完整性全部通过。速度比 0.136–6.504×，21 项领先 RG16，19 项落后。因此本批功能门禁通过，性能目标仍需推进。

| 负样本 | RG16/new 速度比 |
| --- | --- |
| tokens-dense-long-4m-byte-word-count-matches-file | 0.361× |
| tokens-dense-long-4m-byte-word-count-matches-stdin | 0.412× |
| tokens-dense-long-4m-unicode-word-count-matches-file | 0.360× |
| tokens-dense-long-4m-unicode-word-count-matches-stdin | 0.437× |
| tokens-dense-long-4m-invalid-byte-word-count-matches-file | 0.362× |
| tokens-dense-long-4m-invalid-byte-word-count-matches-stdin | 0.381× |
| tokens-dense-long-4m-captures-count-matches-file | 0.588× |
| tokens-dense-long-4m-mixed-unicode-count-matches-file | 0.445× |
| tokens-dense-long-4m-captures-count-matches-stdin | 0.635× |
| tokens-dense-long-4m-mixed-unicode-count-matches-stdin | 0.479× |
| runs-dense-long-4m-nested-nullable-greedy-count-matches-file | 0.136× |
| runs-dense-long-4m-nested-nullable-greedy-count-matches-stdin | 0.144× |
| runs-dense-long-4m-nested-nullable-lazy-count-matches-file | 0.367× |
| runs-dense-long-4m-nested-nullable-lazy-count-matches-stdin | 0.362× |
| runs-dense-continuous-long-4m-nested-nullable-greedy-count-matches-file | 0.184× |
| runs-dense-continuous-long-4m-nested-nullable-greedy-count-matches-stdin | 0.201× |
| runs-dense-continuous-long-4m-nested-nullable-lazy-count-matches-file | 0.353× |
| runs-dense-continuous-long-4m-nested-nullable-lazy-count-matches-stdin | 0.370× |
| byte-absence-absent-long-4m-byte-pair-word-count-matches-file | 0.955× |

密集 byte/Unicode word、captures 和 nullable 枚举是后续热点；负结果不是语义失败，也不能作为全面超越 RG 的证据。先前[单模式启动](single-source-startup.md)的八个负样本及[Rust pattern](rust-pattern-validation.md)对 `604d1c3` 的 14 个负样本继续保留。

## 剩余范围

继续优化密集匹配、一般正则候选与 count 路径；补 source 长度、u32 repetition、logical AST nest、编译临时内存的资源配置。此前 32 个有限 probes 发现的接受限制差距仍是后续范围。冷缓存、规则密集语料与 foreign runtime 继续补证，整体目标保持 active。

## 原始日志

- [native-regex-focused.log](native-regex-focused.log)：原始 203 bytes，SHA-256 `7328bc6e918e634736895a9c153a5653597264d7be49ca0a61b6ff47ae4dac1c`；归档仅统一末尾换行。
- [native-regex-debug.log](native-regex-debug.log)：原始 348 bytes，SHA-256 `8ca1cd3b6428abcc5218d5faafc6270ed103cdef6e984ef38033fa39cd4859d6`；归档仅统一末尾换行。
- [native-regex-release.log](native-regex-release.log)：原始 351 bytes，SHA-256 `1dd4dfd6fd345174ffff787efb7840b13d1fa9948f98703175834bbdf3d8be5a`；归档仅统一末尾换行。
- [native-regex-build.log](native-regex-build.log)：原始 166 bytes，SHA-256 `691b4e9688769e31447acc728ff4321e46602c3d7305a4ff217b053eb0f9b074`；归档仅统一末尾换行。
- [native-regex-library-build.log](native-regex-library-build.log)：原始 196 bytes，SHA-256 `21480a2cbafb2e5aedf1b7e5589e4242cd104587ea5c43c68d4d8fa7c05d2e26`；归档仅统一末尾换行。
- [native-regex-windows.log](native-regex-windows.log)：原始 178 bytes，SHA-256 `2152d129d4ec7170d68a3cdc3ba52117962f1d31f6b930cadfe6e1d055e442ad`；归档仅统一末尾换行。
- [native-regex-macos.log](native-regex-macos.log)：原始 173 bytes，SHA-256 `37e1acff3c4e7acc6bf2f6d8276ed617392b9c9395325e3a2f3b19b3433777d1`；归档仅统一末尾换行。
