# 未对齐向量加载

pair/trie 扫描用 `input[offset..][0..32].*` 读取 32 字节窗口。Zig/LLVM 对第二个窗口（`offset + 1`）没有对齐保证，生成的代码用 16 字节 load 加 `vpslldq`/`vinserti128`/`vpinsrb` 拼接，单窗口膨胀到上百条指令。改成显式 `*align(1) const @Vector(32, u8)` 后，编译器直接发出未对齐的 `vmovdqu`。冻结候选 SHA-256 `84e176e91ab8c5038f71bc4d2e2655aefb60314eda8e445a0d970fd5f5b27301`；源码树与依赖哈希见 [freeze](unaligned-vector-loads-freeze.json.gz)。

## 实现

- `Literal.find`、`Literal.pairWindow`、`LiteralSet.candidate` 的首字节回退、`nibbleCandidate`（16/32-lane）、`wideBits`、`pairWindowBits` 共 12 处窗口读取改为 `@as(*align(1) const Vec, @ptrCast(input[offset..].ptr)).*`。
- 读取边界不变：调用点已保证 `offset + width <= input.len`；`align(1)` 只放宽对齐假设，不改变别名或初始化规则。
- 语义与候选顺序完全不变，仅代码生成改变；`diverse-10` 的指令数从 124M 降到 80M。

## 结果

固定 CPU4、32 MiB 生成 ASCII、15 样本丢弃 3，输出逐字节一致；old 为上一提交 `b60aecf` 的候选。diverse 模式集为 `azz0000`、`bzz0001` 等 100 个前缀各异的两字节前缀模式：

| 模式集 | 类型 | 模式数 | rg/new | new/old |
| --- | --- | --- | --- | --- |
| shared | -F 匹配 | 1 | 0.947× | 0.942× |
| shared | -F 匹配 | 10 | 1.137× | 0.918× |
| shared | -F 匹配 | 100 | 1.380× | 1.051× |
| shared | -F 无匹配 | 100 | 1.237× | 0.946× |
| shared | regex 匹配 | 100 | 1.917× | 0.961× |
| shared | regex 无匹配 | 100 | 0.938× | 0.986× |
| diverse | -F 无匹配 | 10 | 0.985× | 1.424× |
| diverse | -F 无匹配 | 100 | 0.893× | 1.039× |
| diverse | regex 无匹配 | 10 | 1.114× | 1.651× |
| diverse | regex 无匹配 | 100 | 0.892× | 1.045× |

`diverse-10` 从 0.70× 提升到 0.99–1.11×；`diverse-100` 从 0.86× 到 0.89×。共享前缀集合的 0.94–0.98× 是测量噪声（其路径为 common/single 扫描，同批 bash 计时为 1.02–1.20×）。`diverse-100` 仍落后约 5–10%，负项保留。同批 bash 直接计时（每个 case 20 次）显示 fixed 1/10/100 为 1.02/1.19/1.20×、regex 为 1.03/1.17/1.69×、diverse-10 为 1.07/1.08×、diverse-100 为 0.94/0.95×。

- [40 项一般正则](unaligned-vector-loads-resource-benchmark.json.gz)：40/40 领先 RG，1.270–23.110×，中位 2.515×；相对 `61ef8ed` 中位 0.983×，26/40 不超过 1，最低 0.847×（复杂 nested-lazy 正则，不走窗口扫描）。
- [九项库基准](unaligned-vector-loads-library-benchmark.json.gz)：九项全部领先 Rust 参考，1.325–2.591×。
- [20 项目录基准](unaligned-vector-loads-discovery.json.gz)：20/20 验证，对 RG 1.082–2.259×；相对 `61ef8ed` 为 0.919–1.044×，14 项负值，目录发现路径未改，属噪声。
- [五场景端到端](unaligned-vector-loads-benchmark.json.gz)：ascii-rare/dense/absent 1.065/1.093/1.388×，regex-dense 1.622×，many-small-files 1.216×，全部领先。

## 完整回归

- Debug/ReleaseFast 各 369 库 + 28 CLI。
- 八套差分全部通过：正则 2096、大输入 596、核心 2093、模式来源 244、编码 900、并行 1056、stdout 536、动态 2512。
- A/B 探针原始数据见 [probe](unaligned-vector-loads-probe.json.gz)。

## 原始日志

- [unaligned-vector-loads-debug.log](unaligned-vector-loads-debug.log)：342 bytes，SHA-256 `4127788e5fcb8d144b2e7cec1cedfd6f6dbe1f2afc432a5f82b18d508fc0afbe`。
- [unaligned-vector-loads-release.log](unaligned-vector-loads-release.log)：352 bytes，SHA-256 `e69d455c60143de292ee6ea23fc238a571276eb0772ade8526c92a7785b6ce0e`。
- [unaligned-vector-loads-build.log](unaligned-vector-loads-build.log)：165 bytes，SHA-256 `3cacc647509cd03977ad12e726f3794f5161ace29d4ff8456fbd38f4897953ee`。
- [unaligned-vector-loads-library-build.log](unaligned-vector-loads-library-build.log)：194 bytes，SHA-256 `01bd73cc891520066e12a2c17e9dffdc6eaa17ef282283581c17fb5d8c9b77cf`。
