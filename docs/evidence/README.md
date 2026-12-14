# 验证证据

这里保存可复现的差分与性能报告。报告中的输入来自固定种子的生成器，reference 是本机 `rg 15.0.0`；不能把有限语料的通过率当作全面兼容证明。

- `initial-differential.json`：最初 Debug 构建的 294 案例，229 通过。测试当时错误地把 `-L` 当成 files-without-match、把 `-h` 当成 no-filename；这些预期已在 suite version 2 修正。其它失败用于驱动实际语义修复。
- `differential.json`：最新一次完整差分。以报告中的 suite version、binary SHA、通过数与失败数为准。
- `benchmark.json`：优化构建的暖缓存端到端基线；逐次核对搜索计数、退出码和原始样本。未测到或未通过的场景不能支持性能结论。
- `streaming-differential.json` / `stream-memory.json` / `streaming-benchmark.json`：流式和二进制功能的最终 499 项差分、15 项内存门禁与五场景性能测量。
- `stream-validation.md` / `stream-gates.json`：最终构建、数据解释、同一二进制身份及完整目标的剩余工作。`*-initial.json` 保留本轮初次验证的原始证据。
- `filters-differential.json` / `filters-benchmark.json` / `filters-validation.md` / `filters-gates.json`：当前 Git/类型/glob 过滤阶段，使用源码构建的 rg16，保存611项差分、96项单测与性能基线；初轮差异单独保留。
- `encoding-*`：完整WHATWG编码阶段，保存1634差分、900非法字节、265内存门禁及默认/显式两套性能数据；`encoding-validation.md`解释结果，initial/scalar保留负结果和早期验证。

最终命令、构建配置和结果解释记录在同目录的验证说明中。完整目标仍包含更多正则/复杂路径语义、结构化输出、库级基准与并行路径；这些工作尚未由当前报告证明完成。
