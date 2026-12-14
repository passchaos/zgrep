# 验证证据

这里保存可复现的差分与性能报告。报告中的输入来自固定种子的生成器，reference 是本机 `rg 15.0.0`；不能把有限语料的通过率当作全面兼容证明。

- `initial-differential.json`：最初 Debug 构建的 294 案例，229 通过。测试当时错误地把 `-L` 当成 files-without-match、把 `-h` 当成 no-filename；这些预期已在 suite version 2 修正。其它失败用于驱动实际语义修复。
- `differential.json`：最新一次完整差分。以报告中的 suite version、binary SHA、通过数与失败数为准。
- `benchmark.json`：优化构建的暖缓存端到端基线；逐次核对搜索计数、退出码和原始样本。未测到或未通过的场景不能支持性能结论。

最终命令、构建配置和结果解释记录在同目录的验证说明中。完整目标仍包含读取器流式状态、二进制策略、更多正则/ignore 语义、库级基准与并行路径；这些工作尚未由当前报告证明完成。
