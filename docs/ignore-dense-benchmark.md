# 规则密集目录基准

`tools/ignore_dense_benchmark.py` 衡量大量 ignore 规则下的遍历与过滤成本。默认生成 2000 条 `.ignore` 规则和 2000 个文件，每个文件恰好一行 `needle`，每 5 个文件被对应规则忽略。

## 方法

- 独立预期：默认 1600 次匹配，`--no-ignore` 为 2000；任何输出差异立即失败。
- 场景：`ignored` 排序路径/单线程、`ignored` 无序/多线程、`no-ignore` 排序路径/单线程；无序场景比较排序后的行，避免线程调度影响字节比较。
- 固定 CPU 集、交替执行顺序、默认 2 warmup + 7 样本，可调 `--rules`、`--files`、`--samples`。
- 计时包含启动、遍历、规则匹配与输出捕获；记录二进制与 zgrep/regexz/icuz/fsz 源码起止哈希。
- 规则文件使用 `.ignore`，不依赖 Git 仓库状态。

## 运行

```sh
python3 tools/ignore_dense_benchmark.py \
  --zgrep zig-out/bin/zgrep \
  --rules 2000 --files 2000 --cpus 4,5,6,7 --threads 1,4 \
  --samples 7 --output /tmp/zgrep-ignore-dense.json
```

## 实现说明

无通配符、无路径分隔符的 basename 规则在加载时进入哈希索引；匹配时按索引与其余规则合并的降序顺序求值，因此源优先级、作用域深度、否定、目录限定与 checkpoint/clone 回滚保持原语义。大小写不敏感来源回退原 glob 路径。

目录任务共享引用计数的完整 `Ignore` 快照；只有读取到 ignore 文件或回退作用域时才写时复制。索引分为不可变 base 与本地增量，回退只下调可见规则数，不分配。`--dirs` 可生成深层树，验证共享快照在大量叶目录下的行为。

当前结果与历史回退见 [冷缓存与规则密集验收](evidence/cold-and-ignore-performance.md)。
