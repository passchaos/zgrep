# 目录任务共享 ignore 快照

在 `2069406` 的共享 base 索引基础上，把整个 `Ignore` 改为引用计数快照：目录任务默认共享，只有读取到 ignore 文件或回退作用域时才写时复制。冻结候选 SHA-256 `924c5deacb1fc610dfdc922331a2bac2c84b7eccb65391977809602995707eca`；构建与依赖哈希见 [freeze](shared-snapshot-freeze.json.gz)。

## 实现

- `Ignore.Shared` 以原子引用计数共享完整规则、文件栈与索引；`clone` 不再复制规则数组。
- `readIgnore` 在真正加入规则前调用 `unique()`，共享时复制一次；叶目录没有 ignore 文件，因此零复制。
- 作用域 `restore` 改为可失败：只有实际移除了文件时才 `unique()` 再回退；子任务持有快照时父作用域复制一次，避免竞态。OOM 由调用方传播，清理路径不吞错。
- `cloneFrom` 从不修改源；共享索引的合并只发生在私有副本中。

## 规则密集结果

深层 2000 规则 + 2000 叶目录，[最终结果](ignore-deep-shared.json.gz)：

| 场景 | 排序/线程 | rg/new | 负项 |
| --- | --- | --- | --- |
| ignored | path/1 | 1.234× | 否 |
| ignored | none/4 | 1.285× | 否 |
| no-ignore | path/1 | 1.440× | 否 |

普通 40 目录，[最终结果](ignore-shallow-shared.json.gz)：

| 场景 | 排序/线程 | rg/new | 负项 |
| --- | --- | --- | --- |
| ignored | path/1 | 1.461× | 否 |
| ignored | none/4 | 1.942× | 否 |
| no-ignore | path/1 | 1.476× | 否 |

深层 4 线程由 0.038×（逐任务克隆）→ 0.214×（仅共享索引）→ **1.285×**（共享完整快照）。

## 完整回归

- Debug/ReleaseFast 各 367 库 + 28 CLI；分配失败路径包含作用域回退的 COW 失败。
- 八套差分全部通过：正则 2096、大输入 596、核心 2093、模式来源 244、编码 900、并行 1056、stdout 536、动态 2512。
- [20 项目录基准](shared-snapshot-discovery.json.gz)：20/20 验证，对 RG 0.973–2.259×；regexz-src/j1 七样本 0.973×，[21 样本复验](shared-snapshot-regexz-j1.json.gz) 0.981×（差值小于 MAD），作为小负项保留。
- [40 项一般正则](shared-snapshot-resource-benchmark.json.gz)：40/40 领先 RG，1.178–24.968×。
- [九项库基准](shared-snapshot-library-benchmark.json.gz)：九项均领先 Rust 参考 1.180–2.536×。

## 原始日志

- [shared-snapshot-debug.log](shared-snapshot-debug.log)：原始 349 bytes，SHA-256 `ab8cdc8e07669c322f2bff22a6428c4f0c00da973ce87e6724ec408e0e5ddacc`；只规范归档末尾换行。
- [shared-snapshot-release.log](shared-snapshot-release.log)：原始 352 bytes，SHA-256 `5c7384a00ba985e29d3c800e2db49b46f83e8449cfa7826ec50638f81bc5cacc`；只规范归档末尾换行。
- [shared-snapshot-build.log](shared-snapshot-build.log)：原始 166 bytes，SHA-256 `691b4e9688769e31447acc728ff4321e46602c3d7305a4ff217b053eb0f9b074`；只规范归档末尾换行。
- [shared-snapshot-library-build.log](shared-snapshot-library-build.log)：原始 196 bytes，SHA-256 `21480a2cbafb2e5aedf1b7e5589e4242cd104587ea5c43c68d4d8fa7c05d2e26`；只规范归档末尾换行。
