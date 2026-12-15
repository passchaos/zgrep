# 字面量候选的提前退出

trie 集合的三字节候选过滤在每个 32 字节窗口都无条件计算 third 掩码。无候选的文本里前两字节已经归零，third 比较是纯开销。现在先检查 `first & second`，非零才计算 third。冻结候选 SHA-256 `94b349b23efc80fd5fad61db4d392caddbe1fa921660ae48d071d78f1ff30060`；源码树与依赖哈希见 [freeze](literal-early-exit-freeze.json.gz)。

## 实现

`LiteralSet.pairWindowBits` 在 `third_ok` 时先用 `@reduce(.Or, mask)` 判断前两字节是否有候选，命中才加载 third 向量并比较。候选密集时多一次 reduce，稀疏时省一次 32-lane 比较与 OR 链；`pairCandidate` 的 128 字节展开不变。

## 结果

固定 CPU4、32 MiB 生成 ASCII、15 样本丢弃 3，输出逐字节一致；old 为上一提交 `2fb4b03` 的候选：

| 类型 | 匹配 | 模式数 | rg/new | new/old |
| --- | --- | --- | --- | --- |
| -F | 匹配 | 1 | 0.903× | 1.075× |
| -F | 匹配 | 10 | 0.701× | 1.064× |
| -F | 匹配 | 100 | 0.730× | 1.094× |
| -F | 无匹配 | 1 | 0.996× | 0.959× |
| -F | 无匹配 | 10 | 0.730× | 1.123× |
| -F | 无匹配 | 100 | 0.823× | 1.076× |
| regex | 匹配 | 1 | 0.613× | 1.077× |
| regex | 匹配 | 10 | 0.754× | 1.130× |
| regex | 匹配 | 100 | 1.225× | 1.241× |
| regex | 无匹配 | 1 | 0.692× | 1.060× |
| regex | 无匹配 | 10 | 0.753× | 1.257× |
| regex | 无匹配 | 100 | 0.715× | 1.121× |

除 `-F` 单模式无匹配的 0.959×（噪声）外，全部提升 6–26%。绝对性能：单模式 0.61–1.00×，10/100 模式 0.70–0.82×，100 个匹配正则 1.23×。负项保留。

- [40 项一般正则](literal-early-exit-resource-benchmark.json.gz)：40/40 领先 RG，1.227–25.793×，中位 2.609×；相对 `61ef8ed` 中位 0.986×，27/40 不超过 1，最低 0.901×。
- [九项库基准](literal-early-exit-library-benchmark.json.gz)：九项全部领先 Rust 参考，1.369–2.615×。
- [20 项目录基准](literal-early-exit-discovery.json.gz)：20/20 验证，对 RG 1.003–2.113×；相对 `61ef8ed` 为 0.918–1.026×，10 项负值，目录发现路径未改，属噪声。

## 完整回归

- Debug/ReleaseFast 各 368 库 + 28 CLI。
- 八套差分全部通过：正则 2096、大输入 596、核心 2093、模式来源 244、编码 900、并行 1056、stdout 536、动态 2512。
- A/B 探针原始数据见 [probe](literal-early-exit-probe.json.gz)。

## 原始日志

- [literal-early-exit-debug.log](literal-early-exit-debug.log)：342 bytes，SHA-256 `ae293dccb429a0090bda06edf49cbe0e440fa72865502098c28da4f73022ca32`。
- [literal-early-exit-release.log](literal-early-exit-release.log)：352 bytes，SHA-256 `64a85a998ccf69ad40febbab03f31c41ee8f7efaa683017e0be500191e500d49`。
- [literal-early-exit-build.log](literal-early-exit-build.log)：165 bytes，SHA-256 `ee01880039c29bd2e0f7c3dce77150f8aa7b85c4b7961eb7e75e7bccf2bffcf4`。
- [literal-early-exit-library-build.log](literal-early-exit-library-build.log)：194 bytes，SHA-256 `c355397829669f9a725f6ffee87bcd78cd86dd2acdebe917bb23894bdf9d610e`。
