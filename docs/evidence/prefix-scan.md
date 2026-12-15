# 正则前缀候选扫描

一次传入大量正则 `-e` 时，合并 alternation 会超过搜索 DFA 的 choice 位宽，退回解释器：50/100 模式约 3.5 s/7.4 s。现在改用每个正则的 `literal_prefix` 构建候选集，只在候选位置用原正则验证。冻结候选 SHA-256 `aeac1ef3af6961e14c2169a1a8ff6517db58cbec92322daf03140aea7bdca558`；源码树与依赖哈希见 [freeze](prefix-scan-freeze.json.gz)。

## 实现

- `LiteralSet.findIndexed(input, from, context, accept)` 复用现有 trie 与前三字节 SIMD 候选过滤，在终结位置把模式索引交给回调；空模式与不区分大小写语义沿用原有路径。
- `Matcher.prefix_set` 在所有 entry 均为 regular、非 extended、`literal_prefix` 长度至少 2 时构建；单模式也启用。前缀集非空时跳过合并 `scan_regular`。
- `PrefixContext.accept` 在候选前缀位置调用原正则 `findFrom` 验证，要求 `found.start == prefix.start`，即前缀必须落在匹配起点；随后仍走 `accepts` 的词/整行边界。捕获组仍写回每个原模式自己的存储。
- `makePrefixSet` 的 `toOwnedSlice`/`create` 失败由 errdefer 释放；`Matcher.init` 的 errdefer 与 `deinit` 都清理 `prefix_set`/`prefix_entries`。分配失败注入测试覆盖并行 worker 初始化。

## 结果

固定 CPU4、32 MiB 生成 ASCII、15 样本丢弃 3，完整计数与输出逐字节校验通过。A/B 使用同一源码，仅切换 `entries.len < 1` 与 `< 2`，即单模式是否启用前缀扫描；模式集为 `needle[0-9]+` 与 `absentNNNN[0-9]+`：

| 类型 | 模式数 | on/off | rg/on |
| --- | --- | --- | --- |
| regex | 1 | 1.038× | 0.437× |
| regex | 10 | 1.008× | 0.420× |
| regex | 100 | 1.015× | 0.401× |
| absent | 1 | 1.792× | 0.453× |
| absent | 10 | 1.012× | 0.408× |
| absent | 100 | 0.989× | 0.243× |

单模式无匹配正则从 0.25× 提升到 0.45×（1.79×），匹配单正则提升 4%；10/100 模式由多正则前缀覆盖，开关差异在噪声内。历史多正则探针中，50/100 模式从解释器约 3.5 s/7.4 s 降到 19/26 ms，相对 rg 为 0.29–0.54×。

绝对性能仍落后 ripgrep 的 Aho-Corasick：单/多正则 0.24–0.45×，负项保留。

- [40 项一般正则](prefix-scan-resource-benchmark.json.gz)：40/40 领先 RG，1.301–27.267×，中位 2.599×；相对 `61ef8ed` 中位 0.998×，23/40 不超过 1，最低 0.771×（`tokens-dense-long-4m-unicode-word-count-matches-file`，该 case 仍 1.841× RG）。`nested-nullable-lazy` 稳定在 0.860×，前缀不适用，负项保留。
- [九项库基准](prefix-scan-library-benchmark.json.gz)：九项全部领先 Rust 参考，1.274–2.606×。`multi-absent-first` 1.274× 与两次复验 1.349–1.375× 在噪声内；该路径不经过前缀扫描。
- [20 项目录基准](prefix-scan-discovery.json.gz)：20/20 验证，对 RG 1.008–2.260×；相对 `61ef8ed` 为 0.890–1.052×，12 项负值，目录发现路径未改，属噪声。

## 完整回归

- Debug/ReleaseFast 各 367 库 + 28 CLI。
- 八套差分全部通过：正则 2096、大输入 596、核心 2093、模式来源 244、编码 900、并行 1056、stdout 536、动态 2512。
- 单模式 A/B 探针原始数据见 [probe](prefix-scan-probe.json.gz)。

## 原始日志

- [prefix-scan-debug.log](prefix-scan-debug.log)：342 bytes，SHA-256 `11c2e6486ceb15ca5953c86a982a217d371c10b00b75e9429075a5c6aadca86c`。
- [prefix-scan-release.log](prefix-scan-release.log)：352 bytes，SHA-256 `7379e8441b7d62418c3117c0db46f3eba81c5c37efd34a4936a0d711c0d27094`。
- [prefix-scan-build.log](prefix-scan-build.log)：165 bytes，SHA-256 `cb939015926f651201cce86978af01a3280b8c0782d377f623010975a4f869d4`。
- [prefix-scan-library-build.log](prefix-scan-library-build.log)：194 bytes，SHA-256 `01bd73cc891520066e12a2c17e9dffdc6eaa17ef282283581c17fb5d8c9b77cf`。
