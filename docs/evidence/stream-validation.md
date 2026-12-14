# 流式读取与二进制搜索验证（2026-12-14）

本轮完成普通行模式的增量读取和二进制策略，完整库目标保持进行中。

## 最终构建与差分

- Zig 0.16.0，Debug 与 ReleaseFast 库单测均 **59/59** 通过。
- `zig build test install -Doptimize=ReleaseFast -j1 --summary all` 成功。
- suite 5 **499/499** 输出字节与退出码一致：299 确定性、200 随机案例，其中75个stream分类和51个binary分类（含此前已有案例）。
- 最终 binary SHA-256：`07d1cedb00442cefd2eeb57b567fb9e12cf227db962c6060a2657d62e7f4cdae`。
- 差分、内存与性能报告的开始/结束 SHA 一致，并使用同一最终二进制。

## 流式与二进制功能

`searchReader` 使用固定大小读取块、可复用的长行缓冲和拥有字节的上下文环。`searchSlice` 与 reader 复用逐行状态；无上下文的字面量完整块复用已有候选扫描。增量 BOM 解码复用 icuz 的 packed UTF-16 解码与标准库 UTF-8 编码，无标记和 UTF-8 数据借用输入。

库默认禁用 binary detection、默认不映射。可配置 quit/convert 与任意检测字节，包括检测字节等于记录终止符。CLI 按显式文件/stdin与遍历文件选择默认convert/quit；--binary强制convert，-a/--null-data禁用检测。标准输出和Summary结果分别处理已交付匹配，避免把before-context停止当成已交付匹配。

Slice/map按64KiB前缀和实际匹配/上下文检测，convert不改变mapped bytes；reader先检查新fill、通知binary再交付行，quit丢弃检测到binary的fill，convert保留偏移并替换记录终止符。CLI Auto mmap在至多10个explicit file paths时使用，目录遍历走reader。参考行为见[../binary-reference.md](../binary-reference.md)。

## 内存与提前退出

[stream-memory.json](stream-memory.json)的ASCII、UTF-16 LE、UTF-16 BE各约256MiB，count/quiet/max-count/慢无限quiet/慢无限max-count共 **15/15** 通过64MiB RSS门禁。ASCII count为2097152，UTF-16各1048575，与rg一致。
最终进程峰值RSS为 **24.32 MiB**（Linux wait4，含进程启动）。未设置RLIMIT_AS；RSS与虚拟地址空间分别处理。有限和慢无限管道的-q/-m1均在EOF前退出，无timeout，producer均回收。

库级测试还证明：

- 8MiB短行输入可用固定512KiB分配器搜索；约1.4MiB带前后上下文输入也可用同样预算。
- 1/2/3/7/31/65536字节块对照slice的events/stats，覆盖Unicode、BOM、损坏UTF16、CRLF/NUL、上下文与EOF。
- 匹配与必要after-context完成后，不会再触发下一次故障读取；必需读取错误会传播。
- 单行和原始输入上限有明确错误，分配失败会释放partial line、decoder和context。

普通行模式内存随最长行、块大小和所需上下文增长；单条任意长行仍需相应内存。跨行模式读取完整输入并受max_bytes约束，此门禁不证明跨行搜索内存与总输入无关。

## 性能影响

固定CPU4、暖缓存、32MiB大文件与512个8KiB小文件，每工具每场景7次交替测量。每次都校验相同计数和退出码；包含启动、I/O和输出捕获。

| 场景 | rg中位数ms | zgrep中位数ms | rg / zgrep |
| --- | ---: | ---: | ---: |
| ascii-rare | 4.687 | 4.183 | 1.121× |
| ascii-dense | 16.476 | 11.820 | 1.394× |
| ascii-absent | 4.865 | 4.780 | 1.018× |
| regex-dense | 37.084 | 20.583 | 1.802× |
| many-small-files | 5.004 | 4.973 | 1.006× |

本次五个中位数均领先；无匹配和小文件分别只领先约1.8%与0.6%，不足以证明稳定优势。主机负载约2.16（32个逻辑CPU），原始样本与范围在[streaming-benchmark.json](streaming-benchmark.json)。这组暖缓存CLI数据不能支持所有模式、真实数据、冷磁盘、库级API或其它硬件的性能结论。

## 证据与剩余目标

首轮498/499的Auto mmap差异已修复并归档到[streaming-differential-initial.json](streaming-differential-initial.json)，首轮内存证据也保留。当前报告不覆盖显式编码、完整Git/global/type过滤、所有正则/ignore语义、通用JSON/替换输出、并行搜索和Rust库级性能基准。这些仍是[完整目标矩阵](../roadmap.md)的待完成项。
