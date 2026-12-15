# 单模式启动复用与目录对照

`cli.patterns.load` 在只有一个 `.pattern` 来源且现有唯一 pattern 内容一致时，验证 UTF-8 后复用原有数组和借用 slice，省去去重 hashmap、收集数组及替换数组的分配。文件来源、多来源以及失败回滚仍走原路径。就近测试用禁止后续分配的 allocator 验证数组身份、所有权、直接构造非法 UTF-8 和不同值来源的 OOM 回滚。

本批源码基于 zgrep `3eb0d64`；共享 regexz 构建源为 `55deeff38459068383b32bf6b0c7352386d4a730`，未包含后续 typed native regex 工作。Zig 0.16.0，ReleaseFast native 构建通过；CLI focused 11/11 通过。完整模式来源差分 244/244 通过，binary/tooling 起止完整性校验通过。

## 目录实测

[完整报告](single-source-discovery-benchmark.json.gz) 保留五种语料、j1/j2/j4/j0、每组三版本七个样本与轮换顺序。所有进程固定 CPU 4–7，j0 与 j4 都实际使用四个工作线程；每次调用以独立 bytes count oracle 验证全部文件计数和退出码。20/20 比较通过，source/corpus/binary 起止完整性均通过。报告负载均值约 3.5，结果只代表这次主机运行。

对 RG16 的速度比为 1.086–2.289×，对 `3eb0d64` 为 0.936–1.082×。对前版仍有八个 median 负样本，不能据此宣称所有目录回退已解决：

| 场景 | 线程请求 | 相对前版变慢 |
| --- | --- | --- |
| hierarchy-small | 4 | 1.442% |
| hierarchy-small | 0 | 0.268% |
| deep-chain | 1 | 5.465% |
| uneven-hierarchy | 1 | 2.211% |
| uneven-hierarchy | 0 | 6.843% |
| ripgrep-crates | 4 | 0.051% |
| ripgrep-crates | 0 | 1.628% |
| regexz-src | 4 | 2.476% |

负项定义为 median 大于前版，没有显著性阈值。先前对 `604d1c3` 的 14 个负项仍保留在 [Rust pattern evidence](rust-pattern-validation.md)；此次基线不同，不能替代或抹掉原报告。源码审计能确定单模式加载的额外分配，未发现证据将先前最大负项归因到 literal 计数、目录队列或 regexz VM。

报告内二进制 SHA-256 为：

- 新版：`e7bc075762554e5df8705c0235902e66cd4c46856953f14e84279a2bd2d72ee7`。
- `3eb0d64`：`8ecd5e0685a3b9e8ed648aced06bffa5eac787e0620d6555cc0bb300532ffda7`。
- RG16 `3e85c6c148fdce38a99ceeb9d2780dc7b03b4a4f`：`b34d842ed953e640337d17e5ab29530713d76cdc446172f311617e47beea720d`。

[模式差分报告](single-source-patterns.json.gz) 保存 244 项完整结果。构建和 focused 日志归档：

- `single-source-focused.log`：原始 200 bytes，SHA-256 `fa015788e0783715637483b5d9d87c24268f841bea80f88b505565b903da2bf0`；归档仅统一末尾换行。
- `single-source-build.log`：原始 166 bytes，SHA-256 `691b4e9688769e31447acc728ff4321e46602c3d7305a4ff217b053eb0f9b074`；归档仅统一末尾换行。
