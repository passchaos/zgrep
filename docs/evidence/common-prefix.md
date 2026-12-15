# 最长公共前缀过滤多模式候选

4 个以上 needle 的集合走 trie，但候选过滤只有前三字节的 pair 通道。共享长前缀的模式（批量 `-e` 常见形态）可以用整段公共前缀扫描，候选更精确且能复用 `Literal` 的 first/last SIMD 扫描器。冻结候选 SHA-256 `09c4b12bc90812405c6245aac3f7242ed5d8af1b5d98b9fcfd9e5ea73cb84656`；源码树与依赖哈希见 [freeze](common-prefix-freeze.json.gz)。

## 实现

- `commonPrefix` 按折叠后的字节计算全部 needle 的最长公共前缀。
- `LiteralSet` 新增 `common: ?Literal`：集合非空、needle 至少 4 个、公共前缀至少 3 字节时构造，`deinit` 释放；`candidate` 在 `single` 之后优先调用它，命中位置再走 trie 验证。
- 任何 needle 匹配都必然以公共前缀开头，因此候选集合只收紧不漏报；词/整行 `accept` 与空集合路径不变。前缀不足 3 字节的集合继续使用 pair 过滤。

## 结果

固定 CPU4、32 MiB 生成 ASCII、15 样本丢弃 3，输出逐字节一致；old 为上一提交 `3f1ce43` 的候选，模式集共享 `needle` / `absent00` 前缀：

| 类型 | 匹配 | 模式数 | rg/new | new/old |
| --- | --- | --- | --- | --- |
| -F | 匹配 | 1 | 1.072× | 1.049× |
| -F | 匹配 | 10 | 1.117× | 1.644× |
| -F | 匹配 | 100 | 1.252× | 1.621× |
| -F | 无匹配 | 1 | 0.914× | 0.856× |
| -F | 无匹配 | 10 | 1.075× | 1.327× |
| -F | 无匹配 | 100 | 1.270× | 1.586× |
| regex | 匹配 | 1 | 0.979× | 0.976× |
| regex | 匹配 | 10 | 1.167× | 1.488× |
| regex | 匹配 | 100 | 2.058× | 1.651× |
| regex | 无匹配 | 1 | 1.101× | 0.972× |
| regex | 无匹配 | 10 | 1.074× | 1.520× |
| regex | 无匹配 | 100 | 1.004× | 1.430× |

10/100 模式从 0.66–0.84× 提升到 1.00–2.06×，多模式全部达到或超过 ripgrep。单模式不经过 `common`，0.91–1.10× 与 0.97–1.05× 是噪声；复验 `-F` 单模式无匹配为 1.02–1.10×。该收益依赖共享前缀，前缀各异的集合仍走 pair 路径，负项保留在各自证据中。

- [40 项一般正则](common-prefix-resource-benchmark.json.gz)：40/40 领先 RG，1.248–23.413×，中位 2.573×；相对 `61ef8ed` 中位 0.997×，21/40 不超过 1，最低 0.890×。
- [九项库基准](common-prefix-library-benchmark.json.gz)：九项全部领先 Rust 参考，1.254–2.566×。
- [20 项目录基准](common-prefix-discovery.json.gz)：20/20 验证，对 RG 1.073–2.200×；相对 `61ef8ed` 为 0.889–1.102×，12 项负值，目录发现路径未改，属噪声。

## 完整回归

- Debug/ReleaseFast 各 368 库 + 28 CLI。
- 八套差分全部通过：正则 2096、大输入 596、核心 2093、模式来源 244、编码 900、并行 1056、stdout 536、动态 2512。
- A/B 探针原始数据见 [probe](common-prefix-probe.json.gz)。

## 原始日志

- [common-prefix-debug.log](common-prefix-debug.log)：342 bytes，SHA-256 `9c482361c06f4d75b3d82cd700b8fc41d3a3a66e0cea5f2afab13c62930494d2`。
- [common-prefix-release.log](common-prefix-release.log)：352 bytes，SHA-256 `7c24aeffe2f952df6ee3604a484b5cb27189147bb12a3596f82eed86276a6d31`。
- [common-prefix-build.log](common-prefix-build.log)：165 bytes，SHA-256 `2179ad16ab4348f5eef418a55a7a9086ac18d63ab942b775652e2d852c31ba85`。
- [common-prefix-library-build.log](common-prefix-library-build.log)：194 bytes，SHA-256 `01bd73cc891520066e12a2c17e9dffdc6eaa17ef282283581c17fb5d8c9b77cf`。
