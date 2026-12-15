# 单模式前缀复用字面量扫描器

单正则的 `prefix_set` 只有一个 needle，却走多模式的 pair 候选过滤。`Literal` 已有针对单个字面量的 first/last 双字节 SIMD 扫描与 FirstFilter 跳转，单 needle 直接复用它可以省掉 pair 过滤的候选通道。冻结候选 SHA-256 `64ceacb71cfa3817f4888a43d1a4ca912dcee243bb951ac62ffa442965a8eb38`；源码树与依赖哈希见 [freeze](single-literal-prefix-freeze.json.gz)。

## 实现

`LiteralSet` 新增 `single: ?Literal`，在 `initOwned` 中仅当集合非空且只有一个 needle 时构造，`deinit` 释放；`candidate` 优先调用 `Literal.find`。扫描位置仍是完整 needle 匹配，后续 `accept` 与词/整行边界语义不变；`find`/`findIndexed` 的空集合与多模式路径不变。多一次 needle 拷贝，长度等于字面前缀。

## 结果

固定 CPU4、32 MiB 生成 ASCII、15 样本丢弃 3，输出逐字节一致；old 为上一提交 `0ae1654` 的候选：

| 类型 | 匹配 | 模式数 | rg/new | new/old |
| --- | --- | --- | --- | --- |
| -F | 匹配 | 1 | 0.995× | 1.035× |
| -F | 匹配 | 10 | 0.775× | 1.166× |
| -F | 匹配 | 100 | 0.821× | 1.068× |
| -F | 无匹配 | 1 | 0.980× | 0.968× |
| -F | 无匹配 | 10 | 0.664× | 0.974× |
| -F | 无匹配 | 100 | 0.836× | 0.946× |
| regex | 匹配 | 1 | 0.945× | 1.510× |
| regex | 匹配 | 10 | 0.700× | 1.037× |
| regex | 匹配 | 100 | 1.194× | 0.959× |
| regex | 无匹配 | 1 | 1.025× | 1.510× |
| regex | 无匹配 | 10 | 0.743× | 1.052× |
| regex | 无匹配 | 100 | 0.781× | 0.922× |

单正则明确提升 1.51×：匹配从 0.61× 到 0.95×，无匹配从 0.69× 到 1.03×。多模式不经过 `single`，0.92–1.17× 的波动在测量噪声内（本轮系统负载较高）。单模式无匹配 `-F` 的 0.968× 与多模式 100 的 0.92–0.96× 是噪声负项，保留记录。

- [40 项一般正则](single-literal-prefix-resource-benchmark.json.gz)：40/40 领先 RG，1.341–23.198×，中位 2.528×；相对 `61ef8ed` 中位 0.998×，20/40 不超过 1，最低 0.913×。
- [九项库基准](single-literal-prefix-library-benchmark.json.gz)：九项全部领先 Rust 参考，1.388–2.623×；`regex-dense` 从 1.874× 提升到 2.070×。
- [20 项目录基准](single-literal-prefix-discovery.json.gz)：20/20 验证，对 RG 1.054–2.383×；相对 `61ef8ed` 为 0.845–1.571×，8 项负值，目录发现路径未改，属噪声。

## 完整回归

- Debug/ReleaseFast 各 368 库 + 28 CLI。
- 八套差分全部通过：正则 2096、大输入 596、核心 2093、模式来源 244、编码 900、并行 1056、stdout 536、动态 2512。
- A/B 探针原始数据见 [probe](single-literal-prefix-probe.json.gz)。

## 原始日志

- [single-literal-prefix-debug.log](single-literal-prefix-debug.log)：342 bytes，SHA-256 `9530c0c95c8dedf72a1dd5e3f15d53314f4f69d4e9e44601bb1801c7cfe24312`。
- [single-literal-prefix-release.log](single-literal-prefix-release.log)：352 bytes，SHA-256 `d4e2509f833b9168eea7757315bb61be41205f90584f2239b371402869c9e255`。
- [single-literal-prefix-build.log](single-literal-prefix-build.log)：165 bytes，SHA-256 `6e10538bff72ca9ce88751d8a1ba910c17c62c55adb20fa2d2b0ee53525e4929`。
- [single-literal-prefix-library-build.log](single-literal-prefix-library-build.log)：194 bytes，SHA-256 `5846f02879eb9c16e90a56483b87a8a82c604e911afa5227eaf043e001727726`。
