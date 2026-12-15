# 正则前缀的整 buffer 扫描

上一提交让带 `literal_prefix` 的正则用前缀候选扫描，但 `canSearchWhole` 只承认纯字面量或字面量集合，`needle[0-9]+` 这类仍逐行调用 `Matcher.find`：32 MiB 文件有 262144 行，每次重新启动候选过滤，单模式 `-c` 约 11 ms。现在前缀安全且程序不能消费行终止符时，允许整 buffer 连续扫描。冻结候选 SHA-256 `8e0ec96a3b35d06bce4b88e62b0d9ef8a96d5743a14cdfbcf706711175ee5aa1`；源码树与依赖哈希见 [freeze](whole-buffer-freeze.json.gz)。

## 实现

- 把 `canMatchTerminator` 的逐 entry 判断提取为 `entryCanMatchTerminator`，原函数改为遍历调用，行为不变。
- `canSearchWhole` 新增分支：regular 的 `literal_prefix` 通过 `safeLiteral`（非空、不含 terminator、CRLF 下不含 `\r`），且 `entryCanMatchTerminator` 为假时允许整 buffer 搜索。空前缀、含行锚点或能消费 terminator 的程序仍逐行。
- 连续扫描复用 `searchCandidates`/`countCandidates`，保留行号、`max_count`、二进制检测、输出事件；`word`/`whole_line`、`invert`、上下文仍在调度层排除。新增 `needle[0-9]+`、`foo\s+`、`^foo`、`foo$` 的 eligibility 测试。

## 结果

固定 CPU4、32 MiB 生成 ASCII、15 样本丢弃 3，输出逐字节一致；old 为上一提交 `fed7dfb` 的候选，仅缺整 buffer 调度：

| 类型 | 模式数 | rg/new | new/old |
| --- | --- | --- | --- |
| regex | 1 | 0.638× | 1.555× |
| regex | 10 | 0.626× | 1.474× |
| regex | 100 | 1.110× | 3.002× |
| absent | 1 | 0.646× | 1.631× |
| absent | 10 | 0.630× | 1.562× |
| absent | 100 | 0.607× | 2.612× |

100 个匹配正则从 0.40× 提升到 1.11×，首次超过 ripgrep；其余 0.61–0.65×，负项保留。差距主要在 32 MiB 映射缺页与进程启动，而非匹配扫描。

- [40 项一般正则](whole-buffer-resource-benchmark.json.gz)：40/40 领先 RG，1.270–23.571×，中位 2.607×；相对 `61ef8ed` 中位 0.990×，27/40 不超过 1，最低 0.802×（`nested-nullable-lazy` 无字面前缀，不走该路径）。
- [九项库基准](whole-buffer-library-benchmark.json.gz)：九项全部领先 Rust 参考，1.359–2.530×；`regex-dense` 从 1.335× 提升到 1.856×。
- [20 项目录基准](whole-buffer-discovery.json.gz)：20/20 验证，对 RG 1.035–2.177×；相对 `61ef8ed` 为 0.909–1.047×，7 项负值，目录发现路径未改，属噪声。

## 完整回归

- Debug/ReleaseFast 各 368 库 + 28 CLI。
- 八套差分全部通过：正则 2096、大输入 596、核心 2093、模式来源 244、编码 900、并行 1056、stdout 536、动态 2512。
- A/B 探针原始数据见 [probe](whole-buffer-probe.json.gz)。

## 原始日志

- [whole-buffer-debug.log](whole-buffer-debug.log)：342 bytes，SHA-256 `a2bd0efe3d35b2c23e2d3484832cd65cdd485815d6421169f2ae3dd9bea454c2`。
- [whole-buffer-release.log](whole-buffer-release.log)：352 bytes，SHA-256 `3d5eaca0ab8a191bfe6d5bf770ed14c5411ce8c0f0d59f3fed0804a2f1e38440`。
- [whole-buffer-build.log](whole-buffer-build.log)：165 bytes，SHA-256 `2179ad16ab4348f5eef418a55a7a9086ac18d63ab942b775652e2d852c31ba85`。
- [whole-buffer-library-build.log](whole-buffer-library-build.log)：194 bytes，SHA-256 `86b3e3027c39c961ee8633f0715d33d4e044ce495a39c07bb3b77820517e1e4a`。
