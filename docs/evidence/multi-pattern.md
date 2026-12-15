# 多字面量模式扫描

当一次传入大量 `-e` 字面量时，原先每个候选位置线性比较全部模式，100 模式仅 0.009×。冻结候选 SHA-256 `18dafaf570a158aec0dcec59e179d64f37582c7f6a11b036dca31c1eedad6873`；构建与依赖哈希见 [freeze](multi-pattern-freeze.json.gz)。

## 实现

- `LiteralSet` 对 4 个以上模式构建字节 trie；候选位置沿共享前缀走一次，终点记录最低模式索引，保留源顺序与同起点不同长度的优先级。
- 候选过滤使用前三字节的 32-lane SIMD 掩码（不区分大小写时先折叠），128 字节展开；候选稀疏时避免扫描所有模式。
- 两个模式仍使用逐模式 cursor，记住永久缺失的竞争者；三个及以上使用联合扫描，避免逐模式重扫后缀。
- 全部路径保持原有 `accept`（词/整行边界）与空模式语义；分配失败由构造方传播。

## 结果

固定 CPU4、32 MiB、15 样本（丢弃 3），完整计数与输出逐字节校验通过：

| 类型 | 模式数 | rg/zgrep | 负项 |
| --- | --- | --- | --- |
| -F | 1 | 1.237× | 否 |
| -F | 2 | 0.949× | 是 |
| -F | 10 | 0.677× | 是 |
| -F | 50 | 0.738× | 是 |
| -F | 100 | 0.804× | 是 |
| regex | 1 | 1.269× | 否 |
| regex | 2 | 0.906× | 是 |
| regex | 10 | 0.684× | 是 |
| regex | 50 | 0.759× | 是 |
| regex | 100 | 0.821× | 是 |

1 个模式仍领先；2 个模式约 0.91–0.95×；10–100 个模式为 0.68–0.82×。相比修复前 100 模式 0.009×，提升约 90 倍，但仍低于 ripgrep 的 Aho-Corasick 扫描。该负项保留，后续可用带失败链的自动机继续消除。

## 完整回归

- Debug/ReleaseFast 各 367 库 + 28 CLI。
- 八套差分全部通过：正则 2096、大输入 596、核心 2093、模式来源 244、编码 900、并行 1056、stdout 536、动态 2512。
- [40 项一般正则](multi-pattern-resource-benchmark.json.gz)：40/40 领先 RG，1.290–23.966×。
- [九项库基准](multi-pattern-library-benchmark.json.gz)：九项均领先 Rust 参考 1.278–2.510×。
- [20 项目录基准](multi-pattern-discovery.json.gz)：20/20 验证，对 RG 1.070–2.107×。

## 原始日志

- [multi-pattern-debug.log](multi-pattern-debug.log)：原始 343 bytes，SHA-256 `e9fc3ea43b9a99a02ccd09f8ebca5ded98823cf7e23bd688c7ecce94b1f13197`；只规范归档末尾换行。
- [multi-pattern-release.log](multi-pattern-release.log)：原始 352 bytes，SHA-256 `8d879053ef98df00f8c2101d363b34f57c7636572ff12f84ab9d36a257b98182`；只规范归档末尾换行。
- [multi-pattern-build.log](multi-pattern-build.log)：原始 166 bytes，SHA-256 `1d08379f5230daed174847f292b44d9c83e30a0713f91972fcbcbc4b42a7a0cf`；只规范归档末尾换行。
- [multi-pattern-library-build.log](multi-pattern-library-build.log)：原始 194 bytes，SHA-256 `86b3e3027c39c961ee8633f0715d33d4e044ce495a39c07bb3b77820517e1e4a`；只规范归档末尾换行。
