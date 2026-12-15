# nibble 候选的第三字节过滤

分组 nibble 只检查前两字节。`azz0000`、`bzz0001` 这类集合的第二字节只落在少数几个值（本例是 a–d），语料中这些字节很常见，候选密度达到每 2–3 字节一个；每个候选都要线性验证 100 个 needle，diverse-100 因此需要 1.39B 指令、约 47 ms。补上所有 needle 第三字节的集合过滤后，候选几乎归零。冻结候选 SHA-256 `299b874474249a6f64068b5961abd48e65b1091b697670bd6d1d173d7a3efec6`；源码树与依赖哈希见 [freeze](nibble-third-byte-freeze.json.gz)。

## 实现

- `buildNibbleGroups` 在构建分组时收集所有 needle 的第三字节（去重）；任一 needle 短于 3 字节或第三字节超过 16 种时禁用该过滤。
- `nibbleCandidate` 的 32-lane 与 16-lane 路径在 pair 候选非零且窗口留出第三字节时，加载 `offset + 2` 向量并与第三字节 splat 集合求交；尾部标量路径逐字节检查。
- 第三字节过滤只做保守拒绝：任何 needle 匹配必然以它的第三字节出现在该位置。新增 20 个 `a0z`…`t0z` 模式的拒绝、接受与长输入测试。

## 结果

固定 CPU4、32 MiB 生成 ASCII、15 样本丢弃 3，输出逐字节一致。diverse 模式集为 `aazz0000`、`bazz0001` 等 100 个前缀各异的模式；同批 bash 直接计时（每个 case 20 次）16 个场景全部领先：

| 模式集 | 类型 | 模式数 | rg/zgrep |
| --- | --- | --- | ---: |
| shared | -F 匹配 | 1 / 10 / 100 | 1.03 / 1.17 / 1.28× |
| shared | -F 无匹配 | 1 / 10 / 100 | 1.06 / 1.09 / 1.24× |
| shared | regex 匹配 | 1 / 10 / 100 | 1.03 / 1.18 / 1.60× |
| shared | regex 无匹配 | 1 / 10 / 100 | 1.07 / 1.12 / 1.03× |
| diverse | -F 无匹配 | 10 / 100 | 1.06 / 5.60× |
| diverse | regex 无匹配 | 10 / 100 | 1.05 / 5.86× |

Python 探针（15 样本）复现 diverse-100 为 6.46/6.94×，相对上一版 7.3–7.8 倍；指令数从 1.39B 降到 125M。shared 集合的 0.91–0.99× 是 Python 子进程固定开销，同批 bash 计时均领先。

- [40 项一般正则](nibble-third-byte-resource-benchmark.json.gz)：40/40 领先 RG，1.251–24.898×，中位 2.516×；相对 `61ef8ed` 中位 0.995×，23/40 不超过 1，最低 0.867×（复杂 nested-lazy 正则，不走字面量扫描）。
- [九项库基准](nibble-third-byte-library-benchmark.json.gz)：九项全部领先 Rust 参考，1.333–2.656×。
- [20 项目录基准](nibble-third-byte-discovery.json.gz)：20/20 验证，对 RG 1.050–2.185×；相对 `61ef8ed` 为 0.917–1.087×，9 项负值，目录发现路径未改，属噪声。
- [五场景端到端](nibble-third-byte-benchmark.json.gz)：ascii-rare/dense/absent 1.241/1.101/1.393×，regex-dense 1.663×，many-small-files 1.247×，全部领先。

## 完整回归

- Debug/ReleaseFast 各 370 库 + 28 CLI。
- 八套差分全部通过：正则 2096、大输入 596、核心 2093、模式来源 244、编码 900、并行 1056、stdout 536、动态 2512。
- A/B 探针原始数据见 [probe](nibble-third-byte-probe.json.gz)。

## 原始日志

- [nibble-third-byte-debug.log](nibble-third-byte-debug.log)：342 bytes，SHA-256 `58beedc0796d7aaa15b05cefdf631fad4a2a0aa5dc11cc1b8e25e54f66346d58`。
- [nibble-third-byte-release.log](nibble-third-byte-release.log)：352 bytes，SHA-256 `13300414bdb00ce372ad0fc9cc5de47237ab8ad965dd6817cf4bfd30759dc909`。
- [nibble-third-byte-build.log](nibble-third-byte-build.log)：165 bytes，SHA-256 `13c9bcb4de4fd17546371bd5d19b2883a2970d910d83c9594376ce7ac3ef73a0`。
- [nibble-third-byte-library-build.log](nibble-third-byte-library-build.log)：194 bytes，SHA-256 `c355397829669f9a725f6ffee87bcd78cd86dd2acdebe917bb23894bdf9d610e`。
