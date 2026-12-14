# Stdout身份过滤与共享文件身份验收

本轮为递归搜索排除stdout目标及其硬链接/跟随别名，显式文件和stdin继续搜索，files模式继续列出目标。先按glob、ignore、类型和隐藏规则过滤，再用inode快筛，只对可能同一对象的文件查询设备号+inode。普通pipe输出不启用排除；目录元数据的inode数组只在身份过滤启用时分配，常态entry保留紧凑布局。

共享能力位于`../fsz`，而非重复实现身份比较。实现前审计了fsz/zui/std接口；fsz没有设备+inode原语，zui的Linux mount ID不能代替设备ID。本轮在fsz补Linux statx、Windows卷序列+完整文件索引、macOS/BSD原生stat，并暴露独立identity模块。fsz根模块与独立模块共享同一类型，已用编译探针验证；独立导入避免macOS watcher框架需求。

## 冻结版本

- zgrep基础提交：`061f9daf33528d5c72cb3812ca94c4e7e18621ec`。
- 源码集合SHA-256：`b5d07911ea52b7b697e7192101d6fbc30bc9e2046cc3e88bf5cc639c9e097f43`。
- CLI SHA-256：`be7bc50f782d8a971832b30d608bc592ad9b1b704c45b2671900e910a26d10ce`。
- 普通pipe旧版：061f9da，SHA-256 `802a99ea0c663a2a7a893af0f686f0eba4cf1e92bf03bd1bbf4c549356e4273c`。
- rg 16.0.0，源码3e85c6c148fdce38a99ceeb9d2780dc7b03b4a4f，SHA-256 `b34d842ed953e640337d17e5ab29530713d76cdc446172f311617e47beea720d`。
- fsz已提交/推送b417c3e与9832093；依赖当前提交`98320939d3186d9958f03a0637f5c13e6c1c3da0`，工作区干净。regexz/icuz版本也在[manifest](stdout-identity-source-manifest.json)中记录。
- Zig0.16.0，ReleaseFast native；所有构建串行-j1，性能与构建分开运行。大JSON以确定性gzip无损保存，manifest保留压缩及原始JSON哈希。

## 功能与平台门禁

| 门禁 | 结果 | 证据 |
| --- | --- | --- |
| zgrep Debug/ReleaseFast库单测 | 各252/252 | [Debug](stdout-identity-debug-tests.log)、[ReleaseFast](stdout-identity-release-tests.log) |
| zgrep ReleaseFast CLI单测 | 16/16 | [日志](stdout-identity-release-cli.log) |
| zgrep native发布构建 | 成功 | [日志](stdout-identity-release-build.log) |
| 实盘stdout差分 | 536/536 | [报告](stdout-identity-differential.json) |
| 核心搜索差分 | 2093/2093 | [报告](stdout-identity-serial-differential.json) |
| 输出块/统计/退出码差分 | 1056/1056 | [报告](stdout-identity-parallel-differential.json) |
| 动态/排序目录差分 | 2512/2512 | [报告](stdout-identity-dynamic-differential.json.gz) |
| 编码/非法字节差分 | 900/900 | [报告](stdout-identity-encoding-fuzz.json) |
| 256MiB输入/RSS/提前退出 | 15/15 | [报告](stdout-identity-stream-memory.json) |
| fsz身份最小测试 | 12/12 | [日志](stdout-identity-fsz-focused.log) |
| fsz Debug/Safe/Fast包测试 | 各153通过、1个reflink跳过 | [Debug](stdout-identity-fsz-debug.log)、[Safe](stdout-identity-fsz-safe.log)、[Fast](stdout-identity-fsz-fast.log) |
| fsz五目标cross | 21/21步骤 | [日志](stdout-identity-fsz-cross.log) |
| zgrep Windows/macOS完整CLI | 编译链接通过 | [日志](stdout-identity-cross-builds.log) |

FsZ包门禁包含135个通用unit（134通过/1个reflink因文件系统支持跳过）、12个identity和7个integration。watch/lock还按规则重复至5次。身份原语的直接编译另覆盖四个BSD目标；foreign backend函数指针强制语义分析。Linux有runtime证据，Windows/macOS/BSD只证明编译，不作runtime声明。

Zgrep最小门禁验证：硬链接/跟随alias排除、不同设备即使同inode也保留、inode不同时零查询、未知inode需完整查询、显式根与stdin绕过、查询失败继续其他文件、取消传播、inode表全部分配失败清理、stdout借用handle不读取/seek/close、metadata失败关闭排除。实际磁盘FD矩阵覆盖67场景×4线程×2排序，初始prefix和身份必须不变；有界-m1/file-size-limit/timeout保护诊断夹具。

新矩阵还暴露了被过滤悬空symlink的跟随失败不应报错。修复为链接自身先使用普通过滤器；成功目录链接的祖先循环检查仍先于普通过滤。对应[初测32项差异](stdout-identity-initial.json.gz)与[rg自检](stdout-identity-reference-selfcheck.json.gz)均保留。

## 身份过滤启用时的性能

[完整原始报告](stdout-identity-active-benchmark.json.gz)，[方法](../stdout-identity-benchmark.md)。

三个场景各512×8KiB普通输入，flat/layered+deep，以及128个stdout硬链接；均有跟随symlink。stdout为搜索树内真实append文件，每次在同一inode重置prefix，独立Python oracle按LF/bytes.count统计全部文件（包含零值）；每次计时核对全部正count、重建完整含零映射、退出码、原始prefix/身份和所有input哈希。

CPU4、5、6、7，j1/2/4/0，各组7次交替样本，加速比为rg中位数/new中位数。计时含启动、发现、读取和append输出，setup/hash/reset/解析不计时；暖缓存，未计fsync。

| 场景 | j1 | j2 | j4 | j0 |
| --- | ---: | ---: | ---: | ---: |
| flat-small | 1.314× | 1.814× | 1.990× | 2.276× |
| layered-deep-small | 1.394× | 1.618× | 1.798× | 1.641× |
| many-aliases | 1.291× | 1.868× | 1.890× | 1.938× |

12/12组合计数正确且领先rg1.29–2.28倍，无负结果。旧版没有身份过滤，会搜索额外目标/alias，工作量不同，不能作为该矩阵的计时基线。

## 普通pipe性能与旧版

[完整原始报告](stdout-identity-pipe-benchmark.json.gz)，五种分层/深链/不均大小与真实ripgrep-crates、regexz-src场景，三组new/rg/061f9da，CPU4–7，每组7次平衡轮换。每次完整逐文件count与exit验证；source/corpus/binary起止完整性均通过。

| 对rg场景 | j1 | j2 | j4 | j0 |
| --- | ---: | ---: | ---: | ---: |
| hierarchy-small | 1.425× | 1.699× | 1.980× | 1.916× |
| deep-chain | 2.233× | 2.200× | 1.997× | 2.166× |
| uneven-hierarchy | 1.270× | 1.572× | 1.688× | 1.754× |
| ripgrep-crates | 1.057× | 1.386× | 1.550× | 1.584× |
| regexz-src | 1.035× | 1.384× | 1.474× | 1.434× |

20/20组合领先rg1.04–2.23倍。

| 对061f9da场景 | j1 | j2 | j4 | j0 |
| --- | ---: | ---: | ---: | ---: |
| hierarchy-small | 0.990× | 0.991× | 0.992× | 1.126× |
| deep-chain | 1.008× | 1.005× | 1.033× | 0.970× |
| uneven-hierarchy | 0.993× | 0.971× | 0.981× | 1.017× |
| ripgrep-crates | 0.990× | 0.981× | 1.000× | 0.948× |
| regexz-src | 0.988× | 1.019× | 0.981× | 0.975× |

对上一版仍有约0.02–5.5%的负样本（多数约1–3%），全部保留。当前结果不证明每种工作量都优于上一版，也不支持冷缓存或其他机器的结论。[普通pipe初测](stdout-identity-pipe-initial.json.gz)中最多约13.6%的负样本保留；可选inode存储和内联过滤后，最终该矩阵的最大差距约5.5%。

## 后续目标

整体目标保持active。stdout身份缺口已落实并验证，下一步继续扩大正则/ignore语义及规则密集性能、冷缓存、其他架构与平台runtime证据；共享编译资源仍待推进。本文所有性能结论限定于所列本机暖缓存语料，不表示完整目标已经达到。
