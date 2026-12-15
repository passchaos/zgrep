# 冷缓存基准

`tools/cold_cache_benchmark.py` 在每次调用前驱逐语料页缓存，验证磁盘读取路径，而不是复用暖缓存结果。它复用 `benchmark.py` 的语料生成、计数输出解析与统计，并复用 `regex_differential` 的源码清单。

## 方法

- 默认 32 MiB 单文件加 512 个 8 KiB 小文件；`--size-mib`、`--small-files` 可调。
- 每个样本对全部语料执行 `POSIX_FADV_DONTNEED`，再用 `mincore` 检查最大文件的驻留页；非零驻留直接失败，提示使用非 tmpfs 的 `--workdir`。
- 新生成语料先 `fsync`，避免脏页使驱逐无效。
- 默认 2 个丢弃 warmup（同样驱逐），正式 7 样本；`rg` 与 `zgrep` 交替顺序，固定 CPU。
- 每次调用比较退出码与完整 `--count-matches` 输出，并用独立字节扫描生成预期；单文件输出为计数，目录输出为按路径排序的 `path:count`。
- 计时包含启动、磁盘读取与输出捕获；记录二进制/源码起止哈希与负载均值。

## 运行

```sh
python3 tools/cold_cache_benchmark.py \
  --zgrep zig-out/bin/zgrep \
  --samples 7 --size-mib 32 --cpu 4 \
  --workdir /home/passchaos/project-z \
  --output /tmp/zgrep-cold.json
```

`--io-mode no-mmap` 给两端同时传 `--no-mmap`；`--scenario` 可重复过滤场景。语料位于 `--workdir` 下的临时目录，运行结束删除。

## 结果范围

当前证据见 [冷缓存与规则密集验收](evidence/cold-and-ignore-performance.md)。7 样本的冷读中位数会受 NVMe 预读与主机活动影响；出现小于 1 的单项时应先用 21 样本复验再判断回归。工具不会把驱逐失败、输出不一致或哈希漂移当成成功。
