# 核心对齐与性能目标

参考源码为 `~/Work/ripgrep` 的 `grep-matcher`、`grep-regex`、`grep-searcher`、`ignore`、`globset` 和 `grep-printer`。目标保持为可复用的 Zig 库，与 ripgrep 核心搜索功能对齐，且性能超越；CLI 是端到端验证工具。

## 验收矩阵

| 要求 | 需要的证据 | 当前状态 |
| --- | --- | --- |
| 字面量、正则、多模式、Unicode、大小写、词与整行匹配 | matcher 单测、Rust/rg 差分、非法 UTF-8 与空匹配语料 | 原生 byte/Unicode 桥接、Pike、captures 与 Rust 断言已补；2096 正则及 596 完整大输入矩阵通过，编译限制边界继续扩大 |
| 行搜索、反选、计数、上下文、偏移、限制、回调停止 | searcher 单测、输出和退出码差分 | 已实现，持续修复差分 |
| 真正跨行搜索及多模式非重叠迭代 | 跨行匹配块、重叠模式、上下文和所有输出模式差分 | 已补匹配能力分派、相邻行组与原始匹配限额，复杂重叠与反选组合继续验证 |
| 文件、stdin、读取器、受限内存、长行 | slice/reader/file 三路径等价，边界分块、输入错误和内存上限 | 普通行增量读取、分块/长行/错误/内存预算已验证；模式文件/stdin顺序与冲突244项通过；跨行输入受上限约束 |
| BOM、UTF-16、显式编码、binary quit/convert | 编码差分、binary 位置与停止事件 | 完整WHATWG222标签/39编码、增量BOM、binary三策略已实现；1023编码分类、900非法字节、265内存门禁通过；更多平台/复杂组合待验证 |
| ignore / gitignore、glob、隐藏文件、符号链接、类型与过滤 | 临时目录差分、祖先/全局规则、循环、错误继续、优先级 | 祖先/Git/worktree/global、完整231类型、来源优先级、brace/POSIX/字节glob与排序已实现，112项新增过滤差分通过；更多平台/复杂边界待验证 |
| 可配置 printer、only-matching、替换、结构化事件/JSON | 与 grep-printer 结果差分，跨文件 context 和终止符 | 公共Standard/Json、捕获/替换与完整prefix上下文已实现；322项两级库单测、24项CLI单测及2093/1056/2096矩阵通过 |
| 并行目录搜索和资源复用 | 串行/并行结果一致、错误/取消、压力测试 | searchRoots动态目录/文件队列、共享规则、复用、取消与文件块输出已实现；2512目录/1056输出/536stdout差分通过；stdout设备+inode排除复用fsz，显式根/stdin/files保留，1MiB目录门禁为061f9da版本证据 |
| 超越 ripgrep 的性能 | 同机同 CPU、相同结果与工作量、至少 5 次交替测量、库和 CLI 两层 | 历史九项纯搜索及20组目录领先；本轮密集扫描40场景全部领先1.27–23.11倍，目录全部领先1.08–2.26倍；32 MiB 多模式探针 fixed/regex 1–100 模式为 1.00–1.92×（共享前缀）与 0.94–1.07×（前缀各异 100/10），diverse-100 约 0.89× 负项保留。冷缓存（Linux ext4/NVMe）与规则密集目录已补固定 CPU 证据；其他文件系统/网络盘/其他平台runtime仍待验证 |

## 性能门禁

先保证同样模式、同样文件选择和同样匹配数量。基准需包括稀疏/密集/无匹配字面量、大小写、多模式、一般正则、Unicode、长行、大文件、小文件和递归目录。不能用某一个快路径支持全面超越的结论；必须保存原始样本、参考版本、构建参数、CPU、主机负载、语料大小和哈希。

`tools/benchmark.py` 提供五个暖缓存端到端场景；`tools/parallel_benchmark.py` 增加线程数量和自身串行基线；`tools/library_benchmark.py` 对照同一ripgrep源码的三个grep库，在进程内预读/预编译后只测搜索。初测与回退同样保存，后续还需真实源码/日志、冷缓存及其他架构。优化必须有验证后的前后证据。

并行搜索的复用审计已检查 `netz` 的 `std.Io.Group` 使用、`iris-rendering-next` 的 CPU 工作池和 `forge` 的图调度。后两者绑定渲染/计算图状态；当前已复用 Zig 0.16 标准任务组，每个工作者保留独立 Matcher、SearchWorkspace 和输出缓冲，由库维护搜索特有的限额、取消、错误及排序。工作者初始化失败、启动回退、取消及join后的资源释放已通过单测，CLI有界文件块输出通过1056项差分。

## 后续顺序

1. 当前两级 367 项库、28 项 CLI 和共享 regexz 522 项单测通过；最终八套差分共 10033 项通过，含完整 596 项大输入与 2096 项正则。见 [原生正则验收](evidence/native-regex-validation.md) 与 [密集扫描验收](evidence/dense-search-validation.md)。Windows/macOS 编译链接通过，foreign runtime 继续补证。
2. 原生 byte/Unicode 正则使用 typed spans、UTF-8 suffix 共享和 Pike；编译前检查最终图的字节成本，缓存重复类；普通 nullable fallback 和 lazy rune DFA 的重复扫描已修。Rust 编译边界已补 u32 计数量词、16 MiB 源长度、249 层分组、动态 flag/class 栈、重复展开预检与 100 MiB NFA 接受代理；33/33 探针对照通过。编译临时内存峰值与 regex-automata 的逐字节等价仍未对齐。
3. stdout 身份过滤与动态发现已完成；规则密集 `.ignore` 使用字面量哈希索引与引用计数快照：普通 40 目录 1.46–1.94×；2000 叶目录 4 线程 1.285×。多模式从共享 trie 继续改进：正则 `literal_prefix` 候选、整 buffer 连续扫描、单 needle 复用 `Literal` 扫描器、4+ needle 最长公共前缀、pair 溢出后的分组 nibble 过滤，以及全部窗口读取的 `align(1)` 向量加载。32 MiB 探针中 fixed/regex 1–100 模式达到 1.00–1.92×，前缀各异的 100 模式约 0.89× 仍是负项。继续扩大公共 printer 配置与目录过滤复杂边界。
4. 功能门禁通过后优化一般正则候选过滤、多模式、扫描/计数融合、目录调度与缓存，全部前后负样本继续保存。
5. 扩展真实语料、冷缓存和库基准，逐项审核全部要求；证据不足时保持目标进行中。
