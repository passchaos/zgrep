# 两byte前缀最终验证与性能

Zgrep 基于 `3165043`，共享 regexz 基于 `e92a733`。最终冻结二进制 SHA-256 为 `ca502b91508ae3a76bbfccc08ecd15e10f0459ddbeea50c49d9442b88785bd4e`，RG16 为 b34d842e…。[构建快照](ascii-pair-freeze.json.gz)保留所有 src/build/依赖的哈希，构建前后一致，验证与计时使用冻结二进制。

Native Pike复用现有FirstFilter，只有唯一前缀可证明两个必经ASCII消费者且exact masks时才用pair mask；save/原生assertions保原执行，split/optional/loop/wideUnicode/unknown保旧filter。无匹配ASCII pair在进入word断言和Pike线程前跳过。Full/partial、捕获顺序和资源上限保持，计划只eligible程序分配。

## 门禁

共享focused6/6，Debug/ReleaseFast各521/521；zgrep各361/361库+28/28CLI。完整八套共10033项零失败。4MiB无匹配测试start threads/closures=0，25Whitespace combinations、vector/tail/from/captures、disabled-plan/full-partial对照及allocation failures均通过。

| 矩阵 | 通过 | 报告 |
| --- | --- | --- |
| regex | 2096/2096 | [报告](ascii-pair-regex.json.gz) |
| resources | 596/596 | [报告](ascii-pair-resources.json.gz) |
| serial | 2093/2093 | [报告](ascii-pair-serial.json.gz) |
| patterns | 244/244 | [报告](ascii-pair-patterns.json.gz) |
| encoding | 900/900 | [报告](ascii-pair-encoding.json.gz) |
| parallel | 1056/1056 | [报告](ascii-pair-parallel.json.gz) |
| stdout | 536/536 | [报告](ascii-pair-stdout.json.gz) |
| dynamic | 2512/2512 | [报告](ascii-pair-dynamic.json.gz) |

## 最终固定CPU性能

- [40一般正则三组基准](ascii-pair-resource-benchmark.json.gz)：完整4MiB、CPU4、每组7samples，before/new/RG交替；840个样本全部count/RC/bytes/source/tool/input/binary验证通过。40/40领先RG，速度比1.180–29.295×；对固定summary前版0.921–1.376×，13个median负项保留。
- [absence单项21样本串行复验](ascii-pair-absence-repeat.json.gz)：完整4MiB原输入，63samples完整核验，RG/new=1.289×，before/new=1.405×。此前[21样本0.939负项](fixed-summary-absence-repeat.json.gz)保留。
- [九项库基准串行最终版](ascii-pair-library-benchmark.json.gz)：CPU4、32MiB、每组5进程×7内层样本，九项均领先同ripgrep matcher/regex/searcher源码Rust参考1.142–2.523×，全部oracle/binary核验通过。
- [20组目录/真实源码](ascii-pair-discovery-benchmark.json.gz)：CPU4–7、j1/2/4/0、每组三组7samples；count/source/corpus/binary全部通过，20/20领先RG1.029–2.195×。对固定summary前版0.690–1.120×，12个negative保留。

Library与absence最初补充计时短暂并发，已分别保留[library invalid](ascii-pair-library-overlap-invalid.json.gz)和[absence invalid](ascii-pair-absence-overlap-invalid.json.gz)，`performance_valid=false`，不用于结论。上述两项最终报告均独立串行重跑。

## 对前版负项

| 一般正则场景 | before/new |
| --- | --- |
| tokens-sparse-long-4m-unicode-word-count-matches-stdin | 0.982× |
| tokens-sparse-long-4m-captures-count-matches-file | 0.966× |
| tokens-sparse-long-4m-captures-count-matches-stdin | 0.921× |
| tokens-sparse-long-4m-mixed-unicode-count-matches-stdin | 0.985× |
| tokens-dense-long-4m-byte-word-count-matches-file | 0.994× |
| tokens-dense-long-4m-unicode-word-count-matches-stdin | 0.989× |
| tokens-dense-long-4m-captures-count-matches-file | 0.982× |
| tokens-dense-long-4m-captures-count-matches-stdin | 0.923× |
| runs-dense-long-4m-nested-greedy-count-matches-stdin | 0.998× |
| runs-dense-continuous-long-4m-nested-greedy-count-matches-stdin | 0.977× |
| runs-dense-continuous-long-4m-nested-lazy-count-matches-stdin | 0.938× |
| runs-dense-continuous-long-4m-nested-nullable-greedy-count-matches-stdin | 0.987× |
| runs-dense-continuous-long-4m-nested-nullable-lazy-count-matches-stdin | 0.985× |

目录12负项及全部原始samples见完整报告。所有negative定义仅median大于对应基线，没有显著性阈值。此前Native19、dense11、batch7、fixedsummary1负样本及旧目录14、单模式8负项仍保留，不以新报告覆盖。

## 结论范围与后续

本次Linux暖缓存、固定CPU、相同工作量和输出的测试矩阵均已领先RG。整体目标仍保留active：Rust源长度/u32 repetition/logical AST nest/编译临时内存限制、cold cache、复杂规则语料以及foreign runtime继续核对。Windows/macOS编译的证据属于固定summary之前同平台无关主体阶段，当前runtime仍是Linux；不把有限矩阵称为所有参数/输入完全兼容。

## 原始日志

- [ascii-pair-debug.log](ascii-pair-debug.log)：原始 348 bytes，SHA-256 `2749160b993335524c88e1fe3174ba3d725502f190076ae58aaf7d22ae759673`；只规范归档末尾换行。
- [ascii-pair-release.log](ascii-pair-release.log)：原始 351 bytes，SHA-256 `1ace9bbc9fa5f4b46e5d4b9e5f3149ac87bdb1a2f7ec44e4f85bcf4c2291b83c`；只规范归档末尾换行。
- [ascii-pair-build.log](ascii-pair-build.log)：原始 166 bytes，SHA-256 `691b4e9688769e31447acc728ff4321e46602c3d7305a4ff217b053eb0f9b074`；只规范归档末尾换行。
- [ascii-pair-library-build.log](ascii-pair-library-build.log)：原始 196 bytes，SHA-256 `7f35e21ac27387a8c13e0f640e7a0e4f82e5fd6756f19c920a1ef2fa68cebdec`；只规范归档末尾换行。
