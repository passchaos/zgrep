# zgrep

使用 Zig 0.16 编写的搜索库，目标是对齐 ripgrep 的核心搜索功能，并通过可重复的基准证明性能超越。当前是正在开发的实现，尚未达到全部功能与性能目标。

正则引擎复用同级 `regexz`，UTF-16 解码复用 `icuz`。`glob`、忽略规则、搜索事件和文件遍历在检查 `~/project-z` 后新增；这些模块提供搜索特有的语义，不重复实现正则或 Unicode 数据库。

目录过滤支持祖先规则、Git 工作树、全局 excludes、`.rgignore` / `.ignore` 来源优先级、显式 ignore 文件，以及完整的 231 种文件类型。全局配置识别复用 `regexz`；类型名使用 `icuz` 的 Unicode 属性。`fsz` 的 glob 已审计，其边界与错误回退语义不同，当前 glob 保留独立接口并补齐 brace、POSIX ASCII 类和字节匹配。

## 使用

```sh
zig build test -j1
zig build -Doptimize=ReleaseFast -j1
zig-out/bin/zgrep -n -C 2 'foo|bar' src
zig-out/bin/zgrep -t zig 'foo' src
zig-out/bin/zgrep --type-add 'log:*.log' -t log 'WARN' .
python3 tools/differential.py --output docs/evidence/differential.json
python3 tools/benchmark.py --samples 7 --output docs/evidence/benchmark.json
```

`build.zig.zon` 使用相对路径依赖，要求 `../regexz` 与 `../icuz` 存在。调用者通过 `dependency.module("zgrep")` 引入库；命令行入口用于验证和基准。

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

`walk.Options` 接受文件类型 matcher、显式 ignore 文件、Git/父目录开关和环境映射。CLI 提供进程环境；库调用者可通过 `environment` 指定 HOME/XDG/Git 配置来源。规则文件可保留有效行并报告错误行，配置警告与目录访问错误分别记录。排序按目录分量进行深度遍历，多个显式根保留参数顺序。

库默认按原始文本搜索、不使用内存映射；可显式选择 binary quit/convert 和映射。CLI 默认显式文件/stdin 使用 convert，遍历文件使用 quit，`-a` 或 `--null-data` 禁用检测。`--mmap` / `--no-mmap` 可控制后端。二进制事件先于所属读取块的匹配事件，消息与退出码已与 rg 差分验证。

## 当前模块

| 模块 | 职责 |
| --- | --- |
| `matcher.zig` / `literal.zig` | 编译模式、Unicode 适配、多模式、字面量候选过滤 |
| `searcher.zig` | 行搜索、反选、计数、上下文、限制和停止 |
| `search/` / `stream_decoder.zig` | 共享行状态、受限内存读取器、增量 BOM 解码 |
| `input.zig` / `encoding.zig` | 文件存储、Linux 内存映射、整块 BOM 与 UTF-16 解码 |
| `glob.zig` / `ignore.zig` / `walk.zig` | 路径匹配、作用域规则、递归遍历与符号链接 |
| `types.zig` / `filter/` | 完整类型表、Git/全局配置、过滤来源与目录排序 |
| `cli/` | 参数、输出格式与错误报告 |
| `tools/` | 与 ripgrep 的差分和交替顺序性能基准 |

当前 Debug/ReleaseFast 单测 96/96 通过，与本地参考源码构建的 rg 16.0.0 差分 611/611 通过。七次交替测量中，密集字面量、密集正则、稀疏字面量、无匹配分别领先约 1.36×、1.49×、1.08×、1.10×；多小文件仍慢约 13%。此前 256 MiB ASCII/UTF-16 流式门禁 15/15 的证据保留。

当前结论见 [过滤功能验证](docs/evidence/filters-validation.md)；[流式阶段](docs/evidence/stream-validation.md) 和 [初版基线](docs/evidence/validation.md) 保留其各自版本和语料证据。功能矩阵和测试范围见 [docs/parity.md](docs/parity.md)，完整目标及剩余工作见 [docs/roadmap.md](docs/roadmap.md)。当前不承诺完整的 ripgrep 参数兼容、所有正则语义或所有场景都更快。
