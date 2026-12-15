# 固定 summary 计数与常规计划缓存

基于 zgrep `ffdb2e6` / regexz `e92a733`。最终冻结候选 SHA-256 为 `094c921578fce2d210e7308d9dc412a768be9cbe876794c424c6edb47131c394`。[构建与依赖快照](fixed-summary-freeze.json.gz)保留全部 src/build 哈希，构建前后一致，测试和计时使用冻结二进制。

## 实现

统计路径的 CountPlan 在每文件按 Matcher 缓存；none 计划不再每行重新检查字段或复制完整 Program，修复普通 regex-dense 回退。无输出的选择与统计复用预计算结果；回调继续原查询。

有限 literal alternatives 从 compiled IR 按左分支顺序提取，保留 save/captures 回放；仅≤8路径/总literal64bytes、无source assertions/repeat/cycle/variable。LiteralSet/Cursor和原regex winner replay复用，byte/Unicode混合、empty/nonempty优先级及全局编号有门禁。

CLI summary count 仅在无statistics、无replacement、非multiline且固定语言可证明时使用原统计路径，避免静默 Json summary逐match重查。JSON、statistics、replacement、source assertions与multiline继续原路径。五个RG16fixtures与statistics=true强制旧summary逐字节对照通过。

## 验证

Debug/ReleaseFast各361/361库与28/28CLI；共享regexz e92a733两级517稳定。完整八套共10033项零失败：

| 矩阵 | 通过 | 报告 |
| --- | --- | --- |
| regex | 2096/2096 | [报告](fixed-summary-regex.json.gz) |
| resources | 596/596 | [报告](fixed-summary-resources.json.gz) |
| serial | 2093/2093 | [报告](fixed-summary-serial.json.gz) |
| patterns | 244/244 | [报告](fixed-summary-patterns.json.gz) |
| encoding | 900/900 | [报告](fixed-summary-encoding.json.gz) |
| parallel | 1056/1056 | [报告](fixed-summary-parallel.json.gz) |
| stdout | 536/536 | [报告](fixed-summary-stdout.json.gz) |
| dynamic | 2512/2512 | [报告](fixed-summary-dynamic.json.gz) |

## 性能

[40场景三组完整计数](fixed-summary-resource-benchmark.json.gz)：完整4MiB、CPU4、每组三个binary七样本轮换。840samples的count/RC/bytes、binary/source/tool/input与before独立完整性全部通过。对RG16速度比0.977–24.239×，39领先/1负项；对[window v1基线](window-count-before-summary-benchmark.json.gz)为0.804–8.346×，13负项保留。原先四个密集byte-word/mixed负项全部超越RG，历史negative列表保留。

[九项库基准](fixed-summary-library-benchmark.json.gz)CPU4、32MiB、五进程×七内层，oracle与binary hashes全通过，九项均领先Rust参考1.304–2.605×；regex-dense为1.368×。此前[计划缓存前回退](window-count-before-plan-cache-library.json.gz)0.738×报告不删。

| 任一组负样本 | RG/new | before/new |
| --- | --- | --- |
| tokens-sparse-long-4m-captures-count-matches-file | 1.550× | 0.975× |
| tokens-absent-long-4m-byte-word-count-matches-stdin | 1.656× | 0.993× |
| runs-dense-long-4m-nested-greedy-count-matches-file | 2.915× | 0.930× |
| runs-dense-long-4m-nested-greedy-count-matches-stdin | 2.587× | 0.972× |
| runs-dense-long-4m-nested-lazy-count-matches-file | 8.021× | 0.947× |
| runs-dense-long-4m-nested-nullable-lazy-count-matches-file | 24.239× | 0.804× |
| runs-dense-continuous-long-4m-nested-greedy-count-matches-file | 6.791× | 0.970× |
| runs-dense-continuous-long-4m-nested-greedy-count-matches-stdin | 5.291× | 0.965× |
| runs-dense-continuous-long-4m-nested-lazy-count-matches-file | 18.833× | 0.982× |
| runs-dense-continuous-long-4m-nested-lazy-count-matches-stdin | 15.605× | 0.918× |
| runs-dense-continuous-long-4m-nested-nullable-greedy-count-matches-file | 3.345× | 0.954× |
| runs-dense-continuous-long-4m-nested-nullable-greedy-count-matches-stdin | 3.251× | 0.977× |
| runs-dense-continuous-long-4m-nested-nullable-lazy-count-matches-file | 22.775× | 0.820× |
| byte-absence-absent-long-4m-byte-pair-word-count-matches-file | 0.977× | 1.022× |

## 最后一项加样本复验

原七样本byte-absence文件项0.977×，median差64µs小于样本MAD；[同输入21样本复验](fixed-summary-absence-repeat.json.gz)仍为0.939×，慢约6.530%，不能统一归作噪声。所有63samples完整性与count通过。

- rg: median 2625.572 µs / MAD 78.536 µs，21 samples。
- new: median 2797.020 µs / MAD 53.378 µs，21 samples。
- before: median 2801.420 µs / MAD 115.841 µs，21 samples。

后续复用原生两消费者的ASCII candidate masks先拒绝不可能的相邻字节，减少无匹配word assertion成本。整体目标保持active；Rust compile limits/source/AST nest、cold cache、复杂ignore与foreign runtime仍需补证。

## 日志

- [fixed-summary-debug.log](fixed-summary-debug.log)：原始 348 bytes，SHA-256 `e08fc17ac4f130bfcfe826eb3ada167f47aef364e26784b3cbb9399dba727d12`，归档仅规范末尾换行。
- [fixed-summary-release.log](fixed-summary-release.log)：原始 351 bytes，SHA-256 `ee094658c751fe1b361764b9ee492306f199937a682ed2957d59650be49f1dd4`，归档仅规范末尾换行。
- [fixed-summary-build.log](fixed-summary-build.log)：原始 166 bytes，SHA-256 `68bb35f95802c350baa8218babf23a9ad4077e7a615cd479a07b1dda0c5d03fb`，归档仅规范末尾换行。
- [fixed-summary-library-build.log](fixed-summary-library-build.log)：原始 196 bytes，SHA-256 `21480a2cbafb2e5aedf1b7e5589e4242cd104587ea5c43c68d4d8fa7c05d2e26`，归档仅规范末尾换行。
