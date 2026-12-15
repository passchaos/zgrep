# pair 通道溢出后的分组 nibble 过滤

前缀各异的大量模式（例如 100 个 `azz0000`、`bzz0001`）前两字节组合超过 16 个，pair 通道关闭后候选退化为首字节位图；语料几乎每个词首都是字母，trie 验证被淹没，100 模式仅 0.19×。现在把溢出集合按 32 个一组拆成 nibble 过滤组，用 regexz 导出的两字节 nibble 表做保守预筛。冻结候选 SHA-256 `e25e248d47a28bdf793f413a93a21c9d6c58fe6025605e26e50485e1d6def7e4`；源码树与依赖哈希见 [freeze](nibble-overflow-freeze.json.gz)。

## 实现

- regexz `root.zig` 导出 `nibble_filter`（提交 `21755ca`），复用其 8 bucket × 4 nibble 表与 16/32-lane 查表。
- `LiteralSet` 新增 `nibble: []Filter`：仅在集合非空、needle 至少 4 个、无三字节公共前缀、`pair_ok` 为假且区分大小写时构建；每 32 个 needle 一组，任一组命中即候选，trie 仍做精确验证。`deinit` 释放分组数组。
- 扫描在 AVX2 + LLVM 后端用 32-lane `candidates32`，其他目标用 16-lane `candidates`；末尾不足一个窗口时用 splat 单 lane 检查。
- nibble 表只做保守拒绝：任何 needle 匹配必然以它的前两字节开头，被拒绝的位置不可能隐藏匹配。新增 20 个两字节模式（pair 溢出）的候选、拒绝与长输入测试。

## 结果

固定 CPU4、32 MiB 生成 ASCII、15 样本丢弃 3，输出逐字节一致；old 为上一提交 `02424bb` 的候选。diverse 模式集为 `azz0000`、`bzz0001` 等 100 个前缀各异的两字节前缀模式：

| 模式集 | 类型 | 模式数 | rg/new | new/old |
| --- | --- | --- | --- | --- |
| shared | -F 匹配 | 100 | 1.265× | 1.002× |
| shared | regex 匹配 | 100 | 1.911× | 0.995× |
| shared | regex 无匹配 | 100 | 0.999× | 1.721× |
| diverse | -F 无匹配 | 10 | 0.654× | 1.001× |
| diverse | -F 无匹配 | 100 | 0.858× | 4.591× |
| diverse | regex 无匹配 | 10 | 0.688× | 0.996× |
| diverse | regex 无匹配 | 100 | 1.467× | 4.505× |

diverse 100 从 0.19× 提升到 0.86–1.47×（4.5 倍）；32-lane 对比 16-lane 另有 6–7% 提升，早前独立测量为 0.95–0.97×。diverse 10 模式仍走 pair 通道，约 0.65–0.69×，负项保留。shared 集合不受影响，0.92–1.72× 的波动主要是本轮系统负载与 rg 侧异常（regex 无匹配 100 的 old 为 8.8 ms，常态约 5 ms）。

- [40 项一般正则](nibble-overflow-resource-benchmark.json.gz)：40/40 领先 RG，1.283–27.069×，中位 2.508×；相对 `61ef8ed` 中位 0.998×，21/40 不超过 1，最低 0.898×。
- [九项库基准](nibble-overflow-library-benchmark.json.gz)：九项全部领先 Rust 参考，1.392–2.697×。
- [20 项目录基准](nibble-overflow-discovery.json.gz)：20/20 验证，对 RG 1.020–2.144×；相对 `61ef8ed` 为 0.926–1.072×，12 项负值，目录发现路径未改，属噪声。

## 完整回归

- Debug/ReleaseFast 各 369 库 + 28 CLI；regexz 522。
- 八套差分全部通过：正则 2096、大输入 596、核心 2093、模式来源 244、编码 900、并行 1056、stdout 536、动态 2512。
- A/B 探针原始数据见 [probe](nibble-overflow-probe.json.gz)。

## 原始日志

- [nibble-overflow-debug.log](nibble-overflow-debug.log)：342 bytes，SHA-256 `781b312afe3954e46ee0c05d3b1a7b86803436d600d2ae35310aae737e4000dc`。
- [nibble-overflow-release.log](nibble-overflow-release.log)：352 bytes，SHA-256 `9b337eb3bb51c7fc34681f5250ddf42c057ac6b6185f4a4b2076c43c9f4606e1`。
- [nibble-overflow-build.log](nibble-overflow-build.log)：165 bytes，SHA-256 `3f1f173d8689093d4f35e14d20c64d5e59c3f7bb19f22bcb335f7f639b73b479`。
- [nibble-overflow-library-build.log](nibble-overflow-library-build.log)：194 bytes，SHA-256 `5846f02879eb9c16e90a56483b87a8a82c604e911afa5227eaf043e001727726`。
