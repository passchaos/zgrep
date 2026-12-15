# 规则快照索引与深层目录

在 `3edb5df` 的字面量规则索引基础上，继续修复深层规则密集目录。冻结候选 SHA-256 `6f7b271c2156e96973729071d38518e1430f5db348b63f6b30eaeb47f9d0ac17`；构建与依赖哈希见 [freeze](base-index-freeze.json.gz)。

## 问题与实现

2000 条规则 + 2000 个叶目录时，每个目录任务克隆完整规则集并重建索引，4 线程仅 0.038×。现在：

- 字面量索引拆成不可变、引用计数的 `BaseIndex` 与实例本地增量；克隆只复制规则数组并保留 base 索引，不再逐条哈希。
- 作用域回退使用无分配的逻辑截断：下调 `base_rule_count`，匹配忽略过期索引，合并克隆时再丢弃；注入 OOM 仍由调用方传播，不被清理路径吞掉。
- 父作用域在本作用域内克隆子任务后再 restore 时，索引可安全回退；`cloneFrom` 供 `*const` 上下文使用。
- 普通（40 目录）与深层（2000 目录）场景共用同一路径；无规则目录不再产生额外哈希成本。

## 规则密集结果

[深层修复前](ignore-deep-before.json.gz) 4 线程 0.038×。[修复后深层](ignore-deep-base-index.json.gz)：

| 场景 | 排序/线程 | rg/new | 负项 |
| --- | --- | --- | --- |
| ignored | path/1 | 1.201× | 否 |
| ignored | none/4 | 0.214× | 是 |
| no-ignore | path/1 | 1.406× | 否 |

[普通 40 目录](ignore-shallow-base-index.json.gz)：

| 场景 | 排序/线程 | rg/new | 负项 |
| --- | --- | --- | --- |
| ignored | path/1 | 1.414× | 否 |
| ignored | none/4 | 1.932× | 否 |
| no-ignore | path/1 | 1.428× | 否 |

深层 4 线程仍为负项：每任务仍需复制规则数组（2000×48 KiB 量级）并创建任务；单线程与 `--no-ignore` 已领先。该差距保留，后续可用持久化规则段继续消除。

## 完整回归

- Debug/ReleaseFast 各 367 库 + 28 CLI。
- 八套差分：正则 2096、大输入 596、核心 2093、模式来源 244、编码 900、stdout 536、动态 2512 全通过；并行首轮 1055/1056，唯一 `pipe-medium-json-prefix` 为 stdin 管道 rc 抖动，[单例复跑 16/16](base-index-parallel-case-rerun.json.gz) 与[完整复跑 1056/1056](base-index-parallel.json.gz) 通过；[首轮失败报告](base-index-parallel-flake.json.gz)保留。
- [20 项目录基准](base-index-discovery.json.gz)：20/20 验证，对 RG 1.000–2.199×。
- [40 项一般正则](base-index-resource-benchmark.json.gz)：40/40 领先 RG，1.220–26.639×；对前版小负项保留。
- [九项库基准](base-index-library-benchmark.json.gz)：九项均领先 Rust 参考 1.159–2.484×。

## 原始日志

- [base-index-debug.log](base-index-debug.log)：原始 349 bytes，SHA-256 `2fac1cb42e6439dfb8472ca078475f754cbf8b54b86c2da406955597967b3012`；只规范归档末尾换行。
- [base-index-release.log](base-index-release.log)：原始 352 bytes，SHA-256 `ec6dfd9dad4f4d97d49460792e448199c9e10c579d181957ca00607dcc5fda25`；只规范归档末尾换行。
- [base-index-build.log](base-index-build.log)：原始 166 bytes，SHA-256 `691b4e9688769e31447acc728ff4321e46602c3d7305a4ff217b053eb0f9b074`；只规范归档末尾换行。
- [base-index-library-build.log](base-index-library-build.log)：原始 196 bytes，SHA-256 `21480a2cbafb2e5aedf1b7e5589e4242cd104587ea5c43c68d4d8fa7c05d2e26`；只规范归档末尾换行。
