# zgrep

使用 Zig 0.16 编写的搜索库，目标是对齐 ripgrep 的核心搜索功能，并通过可重复的基准证明性能超越。当前是正在开发的实现，尚未达到全部功能与性能目标。

正则引擎复用同级 `regexz`，UTF-16 解码复用 `icuz`，文件身份复用 `fsz` 的独立 `identity` 模块。`glob`、忽略规则、搜索事件和文件遍历在检查 `~/project-z` 后新增；这些模块提供搜索特有的语义，不重复实现正则、Unicode 数据库或文件身份原语。

显式编码复用 `icuz.charset.Decoder`，提供完整 WHATWG 的 222 个标签和 39 种编码；CJK 映射表继续由 `icuz` 提供。`-E auto` 自动处理 BOM，`-E none` 保留原始字节，`--no-encoding` 恢复自动模式。显式 UTF-8 会替换非法序列，自动 UTF-8 保留原始字节。

目录过滤支持祖先规则、Git 工作树、全局 excludes、`.rgignore` / `.ignore` 来源优先级、显式 ignore 文件，以及完整的 231 种文件类型。全局配置识别复用 `regexz`；类型名使用 `icuz` 的 Unicode 属性。`fsz` 的 glob 已审计，其边界与错误回退语义不同，当前 glob 保留独立接口并补齐 brace、POSIX ASCII 类和字节匹配。

## 使用

```sh
zig build test -j1
zig build -Doptimize=ReleaseFast -j1
zig-out/bin/zgrep -n -C 2 'foo|bar' src
zig-out/bin/zgrep -t zig 'foo' src
zig-out/bin/zgrep --type-add 'log:*.log' -t log 'WARN' .
zig-out/bin/zgrep -E windows-1251 -n 'привет' logs
zig-out/bin/zgrep --json -r '${1}' '(foo)' src
zig-out/bin/zgrep --stats -o -r '[$0]' 'foo|bar' src
python3 tools/differential.py --output docs/evidence/differential.json
python3 tools/benchmark.py --samples 7 --output docs/evidence/benchmark.json
```

`build.zig.zon` 使用相对路径依赖，要求 `../regexz`、`../icuz` 与 `../fsz` 存在。调用者通过 `dependency.module("zgrep")` 引入库；命令行入口用于验证和基准。

```zig
const std = @import("std");
const zgrep = @import("zgrep");

pub fn main(init: std.process.Init) !void {
    var matcher = try zgrep.Matcher.init(init.gpa, &.{ "foo", "bar[0-9]+" }, .{});
    defer matcher.deinit();
    const searcher = zgrep.Searcher.init(init.gpa, .{ .count_matches = true });
    const stats = try searcher.searchSlice(&matcher, "foo bar123\nnone\n", null);
    std.debug.assert(stats.matched_lines == 1 and stats.matches == 2);
}
```

`searchSlice` 搜索借用的字节；`searchPath` 负责读取、BOM 解码和释放文件数据；`walk.collect` 返回调用者拥有的路径与访问错误。`Sink` 回调接收匹配行、上下文行和组间分隔事件，返回 `false` 可提前停止。回调中的字节借用输入，在回调内消费或自行复制。`Matcher` 拥有模式与缓存；并发调用应为每个工作线程创建独立 matcher。

`searchReader` 接受 `*std.Io.Reader`，普通行搜索按块增量解码，内存随最长行与所需上下文增长。`ReaderOptions` 可设置块大小、单行上限和原始输入上限；达到匹配限制或回调停止后，不再读取后续块。跨行搜索需要完整输入，并受输入上限约束。

`SearchOptions.encoding` 接受 `try Encoding.forLabel(label)`，`bom_sniffing` 控制自动检测及源 BOM 剥离。`searchSlice` 会处理配置的编码；`searchDecodedSlice` 用于已准备好的字节，避免重复解码。匹配、列号和二进制位置均按解码后的 UTF-8 字节计算。完整模式与 BOM 行为见 [编码接口说明](docs/encoding.md)。

批量搜索文件时可创建 `SearchWorkspace`，并调用 `searchPathWithWorkspace` / `searchReaderWithWorkspace`，在文件之间保留输入缓冲。工作区不保留匹配、上下文或编码状态；每个并发工作线程使用自己的工作区，结束后调用 `deinit` 释放。

`parallel.searchPaths` 提供已知路径的有界并行搜索，按输入下标保留结果；`parallel.searchRoots` 在遍历目录期间搜索文件，目录和文件任务共用有界队列，每个工作者复用 matcher 和工作区。ignore 快照共享不可变内容，路径级错误即时报告，取消后 join 并释放待处理任务。CLI 目录搜索使用逐文件管线，支持 `-j` 与 `--sort=path/none`；排序按目录分量访问，多个工作者按文件块输出，大文件转为持锁流式写入，`-j1` 保留串行 printer 的统计和退出码。接口与资源生命周期见 [并行搜索](docs/parallel.md)。

`Matcher.findCaptures` 提供全局多模式编号和命名捕获，返回的视图须在下一次 matcher 搜索前消费。`printer.Standard` 和 `printer.Json` 可直接作为搜索 sink，复用替换缓冲并收集实际输出统计。JSON 保留原始行与偏移，替换只增加每个 submatch 的 replacement 字段；任意字节按字段选择 UTF-8 text 或 base64。接口、生命周期和示例见 [公共输出接口](docs/printer.md)。

`walk.Options` 接受文件类型 matcher、显式 ignore 文件、Git/父目录开关和环境映射。CLI 提供进程环境；库调用者可通过 `environment` 指定 HOME/XDG/Git 配置来源。规则文件可保留有效行并报告错误行，配置警告与目录访问错误分别记录。排序按目录分量进行深度遍历，多个显式根保留参数顺序。

库默认按原始文本搜索、不使用内存映射；可显式选择 binary quit/convert 和映射。CLI 默认显式文件/stdin 使用 convert，遍历文件使用 quit，`-a` 或 `--null-data` 禁用检测。`--mmap` / `--no-mmap` 可控制后端。二进制事件先于所属读取块的匹配事件，消息与退出码已与 rg 差分验证。

## 当前模块

| 模块 | 职责 |
| --- | --- |
| `matcher.zig` / `literal.zig` | 编译模式、Unicode 适配、多模式、字面量候选过滤 |
| `searcher.zig` | 行搜索、反选、计数、上下文、限制和停止 |
| `search/` / `stream_decoder.zig` | 共享行状态、受限内存读取器、增量 BOM 解码 |
| `input.zig` / `encoding.zig` | 文件存储、Linux 内存映射、整块 BOM 与 UTF-16 解码 |
| `encoding/` | WHATWG 标签、增量转码适配与参考读取器批次 |
| `glob.zig` / `ignore.zig` / `walk.zig` | 路径匹配、作用域规则、递归遍历与符号链接 |
| `types.zig` / `filter/` | 完整类型表、Git/全局配置、过滤来源与目录排序 |
| `regex/` / `printer/` | 捕获视图、替换模板、普通/JSON sink 与输出统计 |
| `cli/` | 参数、输出接线与错误报告 |
| `tools/` | 与 ripgrep 的差分和交替顺序性能基准 |

当前 Debug/ReleaseFast 各通过 367 项库单测与 28 项 CLI 单测，共享 regexz 各通过 522 项单测。最终冻结版本通过 2096 项正则、596 项大输入、2093 项核心搜索、244 项模式来源、1056 项并行输出、2512 项动态目录、536 项 stdout 身份与 900 项编码差分，共 10033 项，零失败。大输入保留完整 1/4 MiB 与全部计数，覆盖混合 byte/Unicode、captures、嵌套 greedy/lazy/nullable 与非法 UTF-8。原生字节正则复用 regexz 的 UTF-8 自动机和 ordered Pike 捕获；重复类共享展开，编译前核算有界 IR 成本，普通正则的重复 fallback 和 lazy DFA 成本也已修复。Windows/macOS 编译链接通过，runtime 证据来自 Linux。见 [原生正则验收](docs/evidence/native-regex-validation.md) 、[密集扫描验收](docs/evidence/dense-search-validation.md) 、[批量计数验收](docs/evidence/batch-count-validation.md) 、[固定 summary 验收](docs/evidence/fixed-summary-validation.md)、[最终两byte前缀验收](docs/evidence/ascii-pair-validation.md) 、[Rust 编译边界验收](docs/evidence/rust-compile-limits.md) 、[冷缓存/规则密集验收](docs/evidence/cold-and-ignore-performance.md) 、[规则快照索引验收](docs/evidence/ignore-base-index.md) 、[共享快照验收](docs/evidence/ignore-shared-snapshot.md) 与 [多模式扫描验收](docs/evidence/multi-pattern.md)。

[单模式启动优化](docs/evidence/single-source-startup.md) 单独保留其版本与全部正负样本。此前九项纯搜索与 20 组目录性能属于 [Rust pattern 阶段](docs/evidence/rust-pattern-validation.md)，对应的 14 个目录负样本继续保留。一般正则性能、Rust 编译限制适配、复杂 ignore、其他文件系统/冷缓存形态及其他平台 runtime 继续推进，整体目标保持 active。

此前输出结论见 [输出与捕获验证](docs/evidence/printer-validation.md)；[编码与工作区验证](docs/evidence/encoding-validation.md)、[过滤阶段](docs/evidence/filters-validation.md)、[流式阶段](docs/evidence/stream-validation.md) 和 [初版基线](docs/evidence/validation.md) 保留其各自版本和语料证据。功能矩阵和测试范围见 [docs/parity.md](docs/parity.md)，完整目标及剩余工作见 [docs/roadmap.md](docs/roadmap.md)。当前不承诺完整的 ripgrep 参数兼容、所有正则语义或所有场景都更快。
