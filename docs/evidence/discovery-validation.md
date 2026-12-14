# 目录流式发现、并行搜索与真实源码验收

本轮把目录搜索从先 `walk.collect` 收集完整路径，改为发现期间就搜索。排序目录采用单工作者按目录分量访问，未排序目录让目录任务和文件任务共用有界队列。`searchPaths` 继续为已知路径提供逐下标结果，新增 `searchRoots` 返回聚合状态并避免保留整个树的路径/结果数组。整体目标仍进行中。

## 复用和资源生命周期

实现前审计了 `parz` 工作池/队列、`fsz` 遍历、`netz` 和 `forge` 的调度。现有兄弟遍历器不提供本库所需的 ignore 来源、Git 边界和符号链接错误规则；本轮复用已有过滤器和 Zig 0.16 `std.Io.Queue` / `Group`，只新增搜索任务调度。

每个工作者预初始化并复用 Matcher、Workspace、替换和输出缓冲。目录 ignore 数组独立，底层不可变规则文件通过原子引用计数共享；最后一个引用使用原始分配器释放。目录/文件路径直接转移给任务，目录任务保存在独立对象中，队列条目为32字节。满队列由当前工作者处理，没有额外工作者启动时走即时深度遍历。完成数在工作者独占状态中累计，join后汇总；共享原子字段隔离缓存行，高水位和匹配状态避免重复写入。

普通路径错误继续，fatal目录错误和文件处理失败计入报告，规则警告只报告；自定义issue返回false停止，返回错误在join/清理后传播。协作token检查在遍历、读取、搜索的规定边界；外部I/O取消和所有退出路径先join，再释放队列、快照和分配器包装。

CLI的`j1`直接写串行printer，多个工作者保持文件块原子输出，256KiB以上转为持锁流式。混合stdin/目录允许普通文件并行，stdin处理器独占。内部串行CLI回调没有其他工作者修改局部token时省去局部搜索检查；显式父token及I/O取消仍保留。接口见[并行搜索](../parallel.md)。

## 冻结源码与二进制

- 基础提交：`30b118bbe72c6935dda07837c0ead4f91076e325`。
- 源码集合SHA-256：`2f67deb2da0ddd786fed1cf2deebac1c7cfde0dcc4872ada1721ba1be55dac50`，完整逐文件清单和报告指纹见[manifest](discovery-source-manifest.json)。
- CLI SHA-256：`802a99ea0c663a2a7a893af0f686f0eba4cf1e92bf03bd1bbf4c549356e4273c`。
- 旧版zgrep为`30b118b`，SHA-256：`29a026f98278483465777044e3fd1af61c4f2cb031b6dd5d7b96e0d2c01feca3`，从已验收的构建缓存保留；未用当前源码重新冒充旧版。
- 参考rg 16.0.0，源码`3e85c6c148fdce38a99ceeb9d2780dc7b03b4a4f`，SHA-256：`b34d842ed953e640337d17e5ab29530713d76cdc446172f311617e47beea720d`。
- Zig 0.16.0、ReleaseFast、native CPU；Zig构建均独立串行`-j1`，全部完成后才测性能。

大报告以确定性gzip无损保存，内容解压后与原JSON逐字节一致。可用`gzip -dc FILE.json.gz`读取；manifest同时记录压缩文件和原始JSON的SHA-256。

## 功能和资源门禁

| 门禁 | 结果 | 证据 |
| --- | --- | --- |
| Debug全量库测试 | 248/248 | [日志](discovery-debug-tests.log) |
| ReleaseFast全量库测试 | 248/248 | [日志](discovery-release-tests.log) |
| ReleaseFast CLI测试 | 14/14 | [日志](discovery-release-cli.log) |
| ReleaseFast native CLI构建 | 成功 | [日志](discovery-release-build.log) |
| 完整核心搜索差分 | 2093/2093 | [报告](discovery-serial-differential.json) |
| 文件块、统计和退出码差分 | 1056/1056 | [报告](discovery-parallel-differential.json) |
| 完整目录发现差分 | 2512/2512 | [报告](discovery-differential.json.gz) |
| 新目录工具的rg自检 | 1256/1256（一次重复） | [报告](dynamic-reference-selfcheck.json.gz) |
| 编码及非法字节差分 | 900/900 | [报告](discovery-encoding-fuzz.json) |
| 256MiB流式输入、RSS和提前退出 | 15/15 | [报告](discovery-stream-memory.json) |
| 目录基准工具的无计时自检 | 20组合/60次搜索 | [报告](discovery-benchmark-selfcheck.json.gz) |

19项dynamic最小门禁包括：搜索先于后续根访问、同目录文件和独立目录并发、相反兄弟规则、队列0/1/64、线程启动失败、路径错误继续、预取消、token唤醒、外部I/O取消、重复stdin独占、初始化和全部目录快照/对象分配失败。

固定1MiB活跃分配预算下，128分支×128文件的16,384个文件均完成，失败数0，释放后活跃分配0；排序的一个工作者和四个工作者都通过，队列容量8。相同预算下`walk.collect`返回OutOfMemory并完整清理。这个门禁计量分配器请求的活跃字节，并非RSS；宽目录entry元数据、深度、规则数组、最长行及跨行完整输入仍影响总内存。

输入门禁覆盖ASCII、自动UTF-16 LE/BE，每个有限输入约256MiB、RSS预算64MiB，最大子进程RSS为21.55MiB。quiet/max-count及慢无限管道均在生产者EOF前退出；未超时、生产线程均join，没有施加地址空间限制。

新目录矩阵包含107个既有过滤目录案例和50个新场景，默认157×4线程×2排序×2重复=2512。每个文件内部记录、替换续行、JSON字段、计数和统计保持精确；未排序只允许整文件块换序。独立oracle验证forest的787个匹配文件、2333匹配行/3211次匹配和scoped的128文件。细节见[目录参考](../dynamic-reference.md)。

## 同工作量的目录与真实源码性能

[完整报告](discovery-benchmark.json.gz)，[运行方法](../discovery-benchmark.md)。

五场景包括1024个分层4KiB文件、768个深链4KiB文件、混合短文件与1/2/4MiB文件，以及只读ripgrep/crates的91个Rust文件和regexz/src的102个Zig文件。生成场景查询needle，真实源码查询pub fn；所有程序使用相同raw/no-ignore/hidden/suffix/fixed/count参数。Python独立遍历并按LF及bytes.count计算全量逐文件oracle，含零匹配文件。

子进程固定CPU4、5、6、7；每个场景×线程请求对rg、新版、旧版各采七次，三组平衡轮换。每次验证/预热/计时都校验完整计数及退出码；报告保留原始stdout/stderr、全量counts、样本、顺序、主机负载以及源码/语料/二进制两端完整性。时间包含启动、发现、读取、搜索和计数输出，页缓存为暖。表中值为参考中位数除以新版中位数。

| 对rg场景 | j1 | j2 | j4 | j0 |
| --- | ---: | ---: | ---: | ---: |
| hierarchy-small | 1.524× | 1.688× | 1.797× | 1.662× |
| deep-chain | 2.258× | 2.091× | 1.945× | 1.950× |
| uneven-hierarchy | 1.304× | 1.644× | 1.628× | 1.523× |
| ripgrep-crates | 1.057× | 1.515× | 1.484× | 1.724× |
| regexz-src | 1.038× | 1.495× | 1.376× | 1.503× |

最终20/20组对rg领先1.04–2.26倍。

| 对旧版场景 | j1 | j2 | j4 | j0 |
| --- | ---: | ---: | ---: | ---: |
| hierarchy-small | 0.990× | 1.073× | 1.141× | 1.130× |
| deep-chain | 1.015× | 0.990× | 1.095× | 1.011× |
| uneven-hierarchy | 0.967× | 1.072× | 1.098× | 1.119× |
| ripgrep-crates | 1.005× | 1.003× | 1.015× | 0.990× |
| regexz-src | 0.959× | 1.005× | 1.008× | 1.014× |

对旧版15/20组中位数领先，五项约1.0–4.2%的负结果完整保留；不能从这次测量推断新版在全部工作量上优于旧版。测量没有冷缓存、默认ignore密集规则、大量输出或其他平台。上一轮纯搜索九场景和20项CLI生成语料结果仍作为30b118b版本的独立证据保留，未改写为本轮测量。

## 修复和保留的初测证据

[发现初测](dynamic-initial-discovery.json)暴露合法目录别名下普通子目录被误判循环；[打印初测](dynamic-initial-printer.json)暴露j1缓冲改变上下文统计、空匹配分隔符与BrokenPipe。修复为只在符号链接边判环，单工作者即时发现/直写。完整[Debug初测](dynamic-debug-initial.json.gz)的38个差异集中在隐式cwd、maxdepth别名和混合stdin的统计；对应修复后的[优化前完整矩阵](discovery-differential-before-serial.json.gz)已全部通过。

性能初测、[串行减少复制前](discovery-benchmark-initial.json.gz)、[路径转移前](discovery-benchmark-before-owned-paths.json.gz)、[串行检查前](discovery-benchmark-before-serial-cancel.json.gz)均保留全部原始样本和负结果。优化后仍存在的五项旧版差距也保留在最终报告。

## 后续目标

整体目标保持active。下一步应补stdout文件身份过滤：源码和有界rg16夹具已证实，递归搜索要排除stdout目标及硬链接，显式文件/stdin与files列表应保留；当前zgrep尚无这项身份过滤，fsz也没有可直接复用的完整设备+inode API。之后继续扩大正则/ignore边界与规则性能、冷缓存、其他平台及共享编译资源。任何更广性能结论都需要对应的同工作量证据。
