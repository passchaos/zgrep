# 单模式统计计数与字面量直达

基于 zgrep `5c0181d` / regexz `e92a733`。冻结候选 SHA-256 `7d1344af8b32f112f10ecf83786dffc864289932b1cce3da6d13aaaab798ed3b`；[完整源码与构建哈希](batch-count-freeze.json.gz) 保留 src/build/依赖的起止身份。

单 fixed Literal/Regular 的统计路径直接用现有 Literal.find 与真实 byte/word/x 规则循环，不重复经过 Matcher 的单模式 set/context；all-literal 与单 fixed Regular 不再重复构建 scan set，纯单 Literal cursor 恢复 null。捕获与输出仍由原 regex replay，不改变策略。

单原子 greedy-star/lazy-plus 签名取自 IR，要求无 source/CLI assertions、capturing groups、notempty 或 longest，以及完整 assertion-free exit；不同 PC 的 lazy head/loop 要求相同 Set、byte mode 和 continuation。统计复用 Set.matches/matchAdvance：greedy nullable 的消费和紧邻空匹配相消，保留 content EOF；lazy-plus 按实际 scalar/byte 计数。仅 count-only 选择该路径，回调保持逐匹配行为。

## 门禁

Debug/ReleaseFast 各 352/352 库与 27/27 CLI。复用已通过两级 517/517 的 regexz e92a733。门禁含 32 个 RG 有限探针、Unicode/invalid byte、CRLF/NUL、physical EOF、回调停止、limits、取消与完整 4 MiB 连续/密集输入。完整八套共 10033 项零失败：

| 矩阵 | 通过 | 报告 |
| --- | --- | --- |
| regex | 2096/2096 | [报告](batch-count-regex.json.gz) |
| resources | 596/596 | [报告](batch-count-resources.json.gz) |
| serial | 2093/2093 | [报告](batch-count-serial.json.gz) |
| patterns | 244/244 | [报告](batch-count-patterns.json.gz) |
| encoding | 900/900 | [报告](batch-count-encoding.json.gz) |
| parallel | 1056/1056 | [报告](batch-count-parallel.json.gz) |
| stdout | 536/536 | [报告](batch-count-stdout.json.gz) |
| dynamic | 2512/2512 | [报告](batch-count-dynamic.json.gz) |

## 固定 CPU 对照

[40 场景三组完整计数](batch-count-resource-benchmark.json.gz)：4 MiB、CPU4、七样本、RG/new/before 轮换；840 samples 的 counts/RC/bytes/binary/source/tool/input 校验全部通过。前版为 dense v1 `fe92291eea9e6b6c8206558815dbefd9c622e6e63f7f22e00cfe4e917812d43e`，RG16 b34d842e…不变。

对 RG 速度比 0.202–25.709×，33 项领先/7 项负样本；对前版 0.878–15.719×，14 负项完整保留。此前[dense 11负样本](dense-search-resource-benchmark.json.gz)和[Native 19负样本](native-regex-resource-benchmark.json.gz)不变。无显著性阈值，median 大于参考即记录。

[九项库基准](batch-count-library-benchmark.json.gz)固定 CPU4、32 MiB、五进程×七内层样本；所有 oracle/binary hashes 通过，九项均领先 Rust 参考 1.077–2.456×。不据不同时间的库报告归因前后变化。

| 任一组负样本 | RG/new | before/new |
| --- | --- | --- |
| tokens-sparse-long-4m-invalid-byte-word-count-matches-stdin | 1.440× | 0.977× |
| tokens-sparse-long-4m-captures-count-matches-file | 1.611× | 0.964× |
| tokens-sparse-long-4m-mixed-unicode-count-matches-file | 1.475× | 0.975× |
| tokens-sparse-long-4m-mixed-unicode-count-matches-stdin | 1.516× | 0.961× |
| tokens-dense-long-4m-byte-word-count-matches-file | 0.677× | 1.144× |
| tokens-dense-long-4m-byte-word-count-matches-stdin | 0.741× | 1.096× |
| tokens-dense-long-4m-invalid-byte-word-count-matches-file | 1.015× | 0.999× |
| tokens-dense-long-4m-invalid-byte-word-count-matches-stdin | 1.136× | 0.964× |
| tokens-dense-long-4m-mixed-unicode-count-matches-file | 0.509× | 1.017× |
| tokens-dense-long-4m-mixed-unicode-count-matches-stdin | 0.557× | 1.028× |
| runs-dense-long-4m-nested-nullable-lazy-count-matches-file | 24.986× | 0.878× |
| runs-dense-long-4m-nested-nullable-lazy-count-matches-stdin | 16.487× | 0.900× |
| runs-dense-continuous-long-4m-nested-greedy-count-matches-file | 6.088× | 0.888× |
| runs-dense-continuous-long-4m-nested-greedy-count-matches-stdin | 4.988× | 0.974× |
| runs-dense-continuous-long-4m-nested-nullable-greedy-count-matches-file | 0.202× | 0.961× |
| runs-dense-continuous-long-4m-nested-nullable-greedy-count-matches-stdin | 0.229× | 1.005× |
| runs-dense-continuous-long-4m-nested-nullable-lazy-count-matches-file | 25.709× | 0.961× |
| runs-dense-continuous-long-4m-nested-nullable-lazy-count-matches-stdin | 16.893× | 0.927× |
| byte-absence-absent-long-4m-byte-pair-word-count-matches-file | 0.908× | 0.991× |

连续 greedy nullable 的选择阶段仍可能先做完整 regex 查找；后续将复用统计签名减少重复扫描。密集 fixed word/mixed 与部分 absence 仍有负项；下一步研究批量字面量 SIMD 计数。整体性能目标保持进行中。

## 原始日志

- [batch-count-debug.log](batch-count-debug.log)：原始 348 bytes，SHA-256 `3eaa464fbb78d338371ddac3ca79e7e5d25118f7bfb47d1299001de2ce18b8b9`；归档仅统一末尾换行。
- [batch-count-release.log](batch-count-release.log)：原始 350 bytes，SHA-256 `2acea3c47be99c8e591a3857936c3cd3ebd009bd4d3808f6041cf758e86efdbf`；归档仅统一末尾换行。
- [batch-count-build.log](batch-count-build.log)：原始 166 bytes，SHA-256 `691b4e9688769e31447acc728ff4321e46602c3d7305a4ff217b053eb0f9b074`；归档仅统一末尾换行。
- [batch-count-library-build.log](batch-count-library-build.log)：原始 196 bytes，SHA-256 `150928d3cdb2aa8af3cd6e30fcd4304497925333d0b33ffd1359ccd27160f5c0`；归档仅统一末尾换行。
