# 真实源码目录与大文件

补充两组非生成语料的端到端验证：ripgrep 源码树（多文件、4 线程）与 128 MiB 单文件（单线程）。冻结候选为 `3ac1c60` 的 `84e176e91ab8c5038f71bc4d2e2655aefb60314eda8e445a0d970fd5f5b27301`。

## 真实源码目录

目录 `/home/passchaos/Work/ripgrep`，固定 CPU 4–7，`--no-ignore -H -c`，每组 15 次取中位：

| 场景 | rg | zgrep | rg/zgrep |
| --- | ---: | ---: | ---: |
| 单字面量 `pub fn` | 5.82 ms | 4.38 ms | 1.329× |
| 单正则 `pub fn [a-z_]+` | 6.10 ms | 4.54 ms | 1.345× |
| 三字面量 | 6.75 ms | 4.65 ms | 1.451× |
| 三正则 | 7.17 ms | 5.52 ms | 1.301× |
| 100 正则 | 7.02 ms | 5.65 ms | 1.242× |
| 100 字面量无匹配 | 6.74 ms | 5.38 ms | 1.252× |

六项全部领先 1.24–1.45×，多模式前缀扫描与整 buffer 调度在真实源码上同样有效。

## 128 MiB 单文件

32 MiB 语料重复四次，固定 CPU4，`--threads=1 -c`，每组 15 次取中位：

| 场景 | rg | zgrep | rg/zgrep |
| --- | ---: | ---: | ---: |
| 单字面量 | 13.72 ms | 14.33 ms | 0.957× |
| 单正则 | 13.15 ms | 12.59 ms | 1.045× |
| 十字面量 | 13.09 ms | 12.55 ms | 1.043× |
| 十正则 | 13.25 ms | 12.54 ms | 1.057× |
| 100 字面量无匹配 | 14.72 ms | 15.33 ms | 0.961× |

大文件受内存带宽约束，两者收敛到 0.96–1.06×；单字面量与 100 字面量无匹配各落后约 4%，作为负项保留。

## 冷缓存

POSIX_FADV_DONTNEED 逐次驱逐、mincore 验证无驻留页，32 MiB、5 样本、CPU4：

| 场景 | rg/zgrep | 负项 |
| --- | ---: | --- |
| ascii-rare | 1.049× | 否 |
| ascii-dense | 1.090× | 否 |
| ascii-absent | 0.964× | 是 |
| regex-dense | 1.228× | 否 |
| many-small-files | 1.035× | 否 |

IO 主导下四项领先，`ascii-absent` 落后 3.6%，作为负项保留。原始数据见 [cold](real-corpus-and-large-file-cold.json.gz)。

## 原始日志

- [real-corpus-and-large-file.log](real-corpus-and-large-file.log)：真实目录原始输出，SHA-256 `b914150b26777b3ab0d3d899776e4a3f07fffee4a6b215cb70bf8e4bdf805e0d`。
- [real-corpus-and-large-file-128m.log](real-corpus-and-large-file-128m.log)：128 MiB 原始输出，SHA-256 `69dfd16a325fd8a43fea96b924332a82ceecd30b3d18804d7ff1d8fb0db07378`。
