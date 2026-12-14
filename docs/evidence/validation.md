# 初版搜索库验证（2026-12-14）

目标仍在进行中：可复用 Zig 库已建立，当前测试语料与五场景基线已经验证，完整核心对齐和性能目标尚未达到。

## 构建与功能证据

- Zig 0.16.0；Debug 和 ReleaseFast `zig build test -j1 --summary all` 均为 **41/41** 通过。
- `zig build -Doptimize=ReleaseFast -j1 --summary all` 成功。
- suite version 3：174 确定性案例 + 200 固定种子随机案例，**374/374** 输出字节和退出码一致。
- reference：rg 15.0.0；参考源码提交 `3e85c6c148fdce38a99ceeb9d2780dc7b03b4a4f`。
- 差分与基准均验证二进制开始/结束 SHA-256 相同；完整记录见 [differential.json](differential.json) 和 [benchmark.json](benchmark.json)。

## 性能基线

ReleaseFast native，固定 CPU 4，32 MiB 大文件与 512 个 8 KiB 小文件，暖缓存，每个程序每场景 7 次计时，交替执行。每次计时都验证完全相同的计数输出和退出码。包含进程启动、文件遍历、读取/映射、匹配和输出捕获成本。

| 场景 | rg 中位数 ms | zgrep 中位数 ms | rg / zgrep |
| --- | ---: | ---: | ---: |
| ascii-rare | 4.890 | 5.580 | 0.876× |
| ascii-dense | 15.640 | 11.173 | 1.400× |
| ascii-absent | 4.639 | 5.450 | 0.851× |
| regex-dense | 35.941 | 20.233 | 1.776× |
| many-small-files | 4.594 | 3.314 | 1.386× |

三个场景领先，稀疏字面量和无匹配场景仍落后。主机负载约 3.33（32 个可用逻辑 CPU），每个场景的原始样本和波动范围都保存在 JSON 中；这些暖缓存进程级结果不能支持真实数据、冷磁盘、任意模式或其它硬件上的结论。

## 实现与剩余工作

正则复用 regexz；UTF-16 复用 icuz 的 decodePacked 与标准库 UTF-8 编码。icuz 的 strict UTF16→UTF8 转换路径在最小 ReleaseFast 用例触发编译器 forward declaration 错误，当前调用路径避开该内核且不修改依赖。

已验证的功能包括字面量/正则、多模式、大小写/词/整行、上下文/反选/计数/限制、跨行分组、only-matching、偏移、BOM、递归 glob/ignore、符号链接和访问错误继续。Linux 大文件可映射，输入存储有可选字节上限。

后续仍需完成受限内存的 reader 流式状态、完整二进制策略、更多 regex/ignore 语义、类型与全局 Git 过滤、通用结构化/替换输出和并行库路径；性能还需真实语料与 Rust 库级对照。完整矩阵见 [../roadmap.md](../roadmap.md)。
