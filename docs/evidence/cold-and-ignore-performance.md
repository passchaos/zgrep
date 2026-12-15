# 冷缓存与规则密集性能

本批新增两个独立基准工具，并修复规则密集目录遍历的真实回退。源码基于 `9929370`，冻结候选 SHA-256 `5b029a70709f261e16425f340cadafd5cea70cbce30572a999c6f4c758feef2f`；构建、依赖与工具哈希见 [freeze](ignore-index-freeze.json.gz)。

## 冷缓存

[cold_cache_benchmark.py](../tools/cold_cache_benchmark.py) 复用暖缓存基准的语料生成、独立计数 oracle、CPU 亲和与二进制哈希；每次调用前对全部语料执行 `POSIX_FADV_DONTNEED`，并用 `mincore` 验证最大文件无驻留页（报告中 `resident_pages_after` 全为 0）。语料需位于非 tmpfs；工具会在仍驻留时明确失败。

默认语料 32 MiB、CPU4、两组交替、每样本重新驱逐：

| 场景 | rg/new | 负项 |
| --- | --- | --- |
| ascii-rare | 0.922× | 是 |
| ascii-dense | 1.037× | 否 |
| ascii-absent | 1.048× | 否 |
| regex-dense | 1.192× | 否 |
| many-small-files | 1.048× | 否 |

[无 mmap 对照](cold-cache-32m-nommap.json.gz) 全部 ≥1.0。首轮 7 样本曾出现 ascii-rare 0.922×；[21 样本复验](cold-cache-rare-21.json.gz) 为 1.041×（no-mmap 1.175×），MAD 与样本分布显示 7 样本结果受 NVMe/预读波动影响。两个 7 样本报告（含[早期首样本慢启动](cold-cache-32m-initial.json.gz)）均保留。

## 规则密集目录

[ignore_dense_benchmark.py](../tools/ignore_dense_benchmark.py) 生成 2000 条 `.ignore` 规则和 2000 个文件，每 5 个文件被对应规则忽略；独立预期为 1600 次匹配（`--no-ignore` 为 2000）。两侧输出必须逐字节一致。

修复前 [0.168×](ignore-dense-before.json.gz)：匹配对每条规则逐项执行 glob。现在为无通配符、无路径分隔符的 basename 规则建立哈希索引，按索引与其余规则合并的降序顺序保留源优先级、作用域、否定、目录限定与 checkpoint/clone 回滚；大小写不敏感来源回退原 glob 路径。

[21 样本最终结果](ignore-dense-21.json.gz)：

| 场景 | 排序/线程 | rg/new | 负项 |
| --- | --- | --- | --- |
| ignored | path/1 | 1.459× | 否 |
| ignored | none/4 | 0.990× | 是 |
| no-ignore | path/1 | 1.463× | 否 |

单线程规则密集为 1.459×，`--no-ignore` 为 1.463×；4 线程无序场景为 0.990×，与参考基本持平，作为负项保留（每个目录任务克隆规则与索引的固定成本）。

## 其余回归

- 全部八套差分 10033/10033 通过；Debug/ReleaseFast 各 367 库 + 28 CLI。
- [20 项目录基准](ignore-index-discovery.json.gz)：20/20 验证，对 RG 为 1.061–2.097×。
- [40 项一般正则](ignore-index-resource-benchmark.json.gz)：40/40 领先 RG，1.279–24.379×；对前版 25 个小负项保留。
- [九项库基准](ignore-index-library-benchmark.json.gz)：九项均领先 Rust 参考 1.045–2.474×。

历史 Native/dense/batch/fixed-summary/ascii-pair/Rust-limits 负样本继续保留。冷缓存结论仅覆盖本机 ext4/NVMe 与这些固定场景；其他文件系统、网络盘与 foreign runtime 仍未验证。

## 原始日志

- [ignore-index-debug.log](ignore-index-debug.log)：原始 349 bytes，SHA-256 `f66b235b905a691d9e9d8869eea09bcc8d4463ef118f35bc3c535fd73af5972f`；只规范归档末尾换行。
- [ignore-index-release.log](ignore-index-release.log)：原始 352 bytes，SHA-256 `34a7b972521fe4004aa3916c7ec6ffddb87d0270b6d400d419ae8bf82bbeacf1`；只规范归档末尾换行。
- [ignore-index-build.log](ignore-index-build.log)：原始 164 bytes，SHA-256 `ee01880039c29bd2e0f7c3dce77150f8aa7b85c4b7961eb7e75e7bccf2bffcf4`；只规范归档末尾换行。
- [ignore-index-library-build.log](ignore-index-library-build.log)：原始 196 bytes，SHA-256 `7afc4fdc732cc4d12b5bf4ca7ce31e12f85871d38fb4f53a3fadd8e85a44014e`；只规范归档末尾换行。
