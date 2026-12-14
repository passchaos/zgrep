# 捕获、替换、JSON 与统计验证

本轮完成可复用的 `printer.Standard` / `printer.Json`、多模式捕获视图、ripgrep 美元替换语法及 CLI `--json` / `--replace` / `--stats`。整体“核心对齐且性能超越 ripgrep”目标继续进行中。

参考为 ripgrep 16.0.0，完整 HEAD `3e85c6c148fdce38a99ceeb9d2780dc7b03b4a4f`，Cargo release locked 构建。本库为 Zig 0.16.0、ReleaseFast、native，构建使用 `-j1`。最终 CLI SHA-256 为 `0348a5ff566026bf719c2301b142fd0171e3f859f37313e4a06b19ef8e8bd507`。

## 复用与行为

捕获复用 `regexz.Captures` 和 VM；UTF-8 检查、JSON 和 base64 复用 Zig 标准库。`regexz.expandMatch` 的 PCRE 语法与 ripgrep 美元语法不同，因此新增有界模板适配。捕获名的内部映射和 Unicode/字节作用域适配均位于 zgrep，没有修改依赖库。依赖版本、完整源码哈希和验证参数见 [manifest](printer-manifest.json)。

普通替换使用转换后缓冲区的 `-o` 前缀；JSON 保留原始行和偏移，只为 submatch 添加 replacement。真实跨行策略合并相邻匹配行，JSON 再按实际跨行 submatch 拆分记录。普通替换中的 LF 保留同一源行前缀，真正跨行替换按转换后的行拆分。

物理 EOF 的尾部空匹配不进入输出 submatches；无可替换 span 时保留原行。统计包含限额后的匹配上下文，序列化 `bytes_printed` 只累计 begin/match/context 及其 LF。目录中晚到 NUL 时，普通 JSON 的已输出匹配保持成功退出，quiet JSON 保留 binary-quit 的结果。

## 门禁

| 验证 | 结果 | 证据 |
| --- | --- | --- |
| Debug 单元 | 170/170 | [日志](printer-debug-tests.log) |
| ReleaseFast 单元 | 170/170 | [日志](printer-release-tests.log) |
| ReleaseFast CLI 构建 | 通过 | [日志](printer-release-build.log) |
| 对 rg16 完整差分 | 1893/1893，其中259项输出，200项随机 | [报告](printer-differential.json) |
| 晚到二进制 JSON 新增参考自检 | 2/2 | [报告](printer-late-selfcheck.json) |
| 默认性能场景计数与退出码 | 5/5，每次调用一致 | [报告](printer-default-benchmark.json) |

差分保留全部原1634项，并加入捕获编号、名称、缺失捕获、替换语法、变长前缀、空匹配、CRLF/NUL、跨行、二进制、stdin、无匹配、错误继续和模式顺序。JSON 只移除两类耗时对象，保留完整 normalized records；每个 end/summary 的 `bytes_printed` 独立对照实际序列化记录长度。单元覆盖回调借用生命周期和所有分配失败点的清理。

首次输出差分212/217和首次完整Debug差分1848/1851分别保留于 [首次输出](printer-output-initial.json) 与 [首次完整差分](printer-differential-initial.json)。最终差分与基准均验证程序在运行前后哈希不变，并与 manifest 的最终二进制一致。

## 性能范围

固定CPU 4，暖缓存，32MiB主语料及512个小文件，每个程序每场景7次交替测量。每次调用校验相同计数 stdout 与退出码，包含进程启动和输出捕获。

| 场景 | rg中位数 ms | zgrep中位数 ms | rg/zgrep |
| --- | --- | --- | --- |
| ascii-rare | 4.593 | 4.117 | 1.116× |
| ascii-dense | 16.293 | 11.155 | 1.461× |
| ascii-absent | 4.710 | 4.285 | 1.099× |
| regex-dense | 32.630 | 20.140 | 1.620× |
| many-small-files | 4.539 | 3.532 | 1.285× |

本次五场景的中位数均领先，范围1.099–1.620×。主机开始负载为 `[6.18017578125, 4.42529296875, 3.791015625]`，此次并非静置主机证据。这组结果只支持列出的暖缓存 CLI 工作量，尚缺独立Rust/Zig库级基准、真实源码/日志、冷缓存及更广正则/编码/并行矩阵。之前显式编码基准的UTF-8、UTF-16LE、GB18030负结果仍保留，本轮没有重测该矩阵。

## 仍需完成

并行目录搜索、更多复杂正则与跨行反选组合、其他平台，以及更广性能证据继续按 [路线图](../roadmap.md) 推进。字节模式与用户 lookaround/conditional/atomic 等特殊组混合、byte Unicode properties、部分PCRE扩展及内部marker冲突明确返回 `UnsupportedRegexFeature`；完整正则对齐尚未完成。接口与借用约束见 [公共输出说明](../printer.md)。
