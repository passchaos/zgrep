# 密集扫描、空计数与三组对照

基于 zgrep `c70d31a` / regexz `9d1b609`。新候选 SHA-256 为 `fe92291eea9e6b6c8206558815dbefd9c622e6e63f7f22e00cfe4e917812d43e`。上一版为 `77a45200b8cb406b71a662c8e4a1e8c64dc5bcc6577118a7c20cdeebc975f452`；RG16 为 `b34d842ed953e640337d17e5ab29530713d76cdc446172f311617e47beea720d`。[完整构建快照](dense-search-freeze.json.gz) 保留 src/build/依赖哈希，测试和计时均使用冻结二进制。

## 实现

固定正文从编译 IR 的唯一保存/字面量/singleton consume 链提取，复用已有 Literal/Set/Cursor；source assertions、split/star/loop、变长路径拒绝该缓存。`scan_literal` 与 source metadata 独立，span 查找走候选，获胜 regex 精确 replay captures，保持全局编号和 inactive groups。多模式与 cursor 保留模式顺序以及每个模式的 byte-match 规则。Metadata/line 策略保持。

单模式的无约束 empty search 在 count-only 时按已验证的 byte 口径直接计数：terminated line 保留 content EOF，physical unterminated EOF 继续抑制，selected line 至少一次。源锚点、word/x、notempty 和多模式拒绝该捷径；callback、limit、CRLF/NUL、Unicode/invalid bytes 和 reader chunk 已交叉验证。

共享 regexz 对无捕获同原子重复正常化，复用 search-only zero-width Plan 与 eager Pike，并修正 NOTEMPTY 同起点重试；所有编译/执行资源上限保持。详见共享仓库的 dense-search 记录。

## 门禁

共享 Debug/ReleaseFast 各 517/517，focused 34/34；zgrep 各 343/343 库与 27/27 CLI，focused 20/20。完整八套共 10033 项全部通过：

| 矩阵 | 通过 | 报告 |
| --- | --- | --- |
| regex | 2096/2096 | [报告](dense-search-regex.json.gz) |
| resources | 596/596 | [报告](dense-search-resources.json.gz) |
| serial | 2093/2093 | [报告](dense-search-serial.json.gz) |
| patterns | 244/244 | [报告](dense-search-patterns.json.gz) |
| encoding | 900/900 | [报告](dense-search-encoding.json.gz) |
| parallel | 1056/1056 | [报告](dense-search-parallel.json.gz) |
| stdout | 536/536 | [报告](dense-search-stdout.json.gz) |
| dynamic | 2512/2512 | [报告](dense-search-dynamic.json.gz) |

## 固定 CPU 性能

[40 项大输入三组对照](dense-search-resource-benchmark.json.gz)：完整 4 MiB、CPU4、七样本、RG/new/before 轮换。840 timed samples 的 counts/RC/bytes/source/tool/input/binary 全部核验成功；before source/binary 独立完整性也通过。新版本对 RG 速度比 0.207–29.375×，29 项领先、11 项负样本；对上一版 0.689–83.205×，仍有11个负样本。此前[Native v2的19负样本](native-regex-resource-benchmark.json.gz)完整保留。

[九项库基准](dense-search-library-benchmark.json.gz)：同 ripgrep matcher/regex/searcher 源码、CPU4、32 MiB、五进程×七内层样本，九项均领先 Rust 参考 1.068–2.557×。该工具为两组对照，前后运行的主机负载不同，不能据跨报告比值归因某项回退；后续恢复单字面量直达路径并做明确 A/B。

下表保留任何一组出现负结果的场景（任一速度比小于1即为该组负项，无显著性阈值）：

| 场景 | RG/new | before/new |
| --- | --- | --- |
| tokens-sparse-long-4m-byte-word-count-matches-file | 1.184× | 0.843× |
| tokens-sparse-long-4m-byte-word-count-matches-stdin | 1.415× | 0.912× |
| tokens-sparse-long-4m-unicode-word-count-matches-file | 1.191× | 0.874× |
| tokens-sparse-long-4m-unicode-word-count-matches-stdin | 1.460× | 0.954× |
| tokens-sparse-long-4m-invalid-byte-word-count-matches-file | 1.325× | 0.985× |
| tokens-sparse-long-4m-invalid-byte-word-count-matches-stdin | 1.446× | 0.991× |
| tokens-sparse-long-4m-captures-count-matches-stdin | 1.091× | 0.884× |
| tokens-dense-long-4m-byte-word-count-matches-file | 0.605× | 1.636× |
| tokens-dense-long-4m-byte-word-count-matches-stdin | 0.682× | 1.607× |
| tokens-dense-long-4m-unicode-word-count-matches-file | 0.947× | 2.573× |
| tokens-dense-long-4m-mixed-unicode-count-matches-file | 0.503× | 1.114× |
| tokens-dense-long-4m-mixed-unicode-count-matches-stdin | 0.538× | 1.105× |
| tokens-absent-long-4m-byte-word-count-matches-file | 1.393× | 0.952× |
| runs-dense-long-4m-nested-greedy-count-matches-file | 2.979× | 0.872× |
| runs-dense-long-4m-nested-greedy-count-matches-stdin | 2.791× | 0.957× |
| runs-dense-long-4m-nested-lazy-count-matches-stdin | 0.685× | 0.689× |
| runs-dense-long-4m-nested-nullable-greedy-count-matches-file | 0.443× | 3.336× |
| runs-dense-long-4m-nested-nullable-greedy-count-matches-stdin | 0.457× | 3.238× |
| runs-dense-continuous-long-4m-nested-nullable-greedy-count-matches-file | 0.207× | 1.185× |
| runs-dense-continuous-long-4m-nested-nullable-greedy-count-matches-stdin | 0.225× | 1.200× |
| byte-absence-absent-long-4m-byte-pair-word-count-matches-file | 0.982× | 1.000× |

剩余热点为密集 word/混合固定正文计数、单原子 nullable greedy 与部分 lazy，以及稀疏启动开销。整体性能目标保持进行中，cold cache/其他平台 runtime/复杂 ignore 与 Rust 编译限制边界继续补证。

## 工具完整性

[三 RG 无计时40/40自检](dense-search-benchmark-selfcheck.json.gz) 与 [九项独立 mocks](dense-search-benchmark-mocks.json.gz) 验证三组轮换、错误阻止计时、hash drift、raw 输出与独立负列表。输入、旧596矩阵及其语义工具未改变。

## 日志

- [dense-search-focused.log](dense-search-focused.log)：原始 198 bytes，SHA-256 `6849ac9e3b323410379d6aced2501d02b2d2e137103fa5d4caa11bbcd433b8c5`；归档仅统一末尾换行。
- [dense-search-debug.log](dense-search-debug.log)：原始 342 bytes，SHA-256 `cf76b801063e14bc2fda4df83ace0bffe58885b83aa14253fdf93a247a31edc4`；归档仅统一末尾换行。
- [dense-search-release.log](dense-search-release.log)：原始 351 bytes，SHA-256 `cbd41b582b1dbf925f3ef6c40e9599f8aebba845461a75255f18605cfabfa501`；归档仅统一末尾换行。
- [dense-search-build.log](dense-search-build.log)：原始 166 bytes，SHA-256 `68bb35f95802c350baa8218babf23a9ad4077e7a615cd479a07b1dda0c5d03fb`；归档仅统一末尾换行。
- [dense-search-library-build.log](dense-search-library-build.log)：原始 196 bytes，SHA-256 `7f35e21ac27387a8c13e0f640e7a0e4f82e5fd6756f19c920a1ef2fa68cebdec`；归档仅统一末尾换行。
