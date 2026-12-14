# 有界并行搜索

`zgrep.parallel.searchPaths` 在一批文件内复用每个工作者的 `Matcher` 和
`SearchWorkspace`。调度复用 Zig 0.16 的 `std.Io.Group`；默认最多十二个逻辑 CPU，
并受路径数量限制。显式 `workers` 指定工作者上限；调用线程也参与搜索。

```zig
var report = try zgrep.parallel.searchPaths(
    allocator,
    io,
    &.{ "foo", "bar[0-9]+" },
    paths,
    .{ .workers = 4, .search = .{ .count_matches = true } },
    null,
);
defer report.deinit();
for (report.results, 0..) |result, index| switch (result) {
    .searched => |value| {
        // value.stats is this path's raw search statistics.
        // value.matched controls the aggregate report.any_match.
        _ = index;
        _ = value;
    },
    .failed => |err| { _ = err; },
    .skipped => {},
};
```

结果数组与输入下标一致，每个下标最多执行一次。`.skipped` 表示未调用处理器；
`.searched` 可以携带 `Stats.stopped` 的部分结果，`.failed` 保留路径级错误。
默认处理器使用普通搜索 API，binary quit 检测到的文件不计入 `any_match`。
一个文件失败后继续处理其余文件；函数自身的初始化失败或外部 I/O 取消会返回错误。

工作者资源预先初始化，`searchPaths` 的实际搜索按原子下标领取任务。`Group.concurrent` 启动失败
时停止增加工作者，已启动的任务和调用线程继续完成未取消的路径。包含 `-` 的整批
输入采用一个工作者，确保 stdin 被独占。路径与模式借用至函数返回。

## 取消与内存

`CancellationToken` 提供 `cancel` / `isCanceled`。token 和父 token 在搜索期间
必须存活且保持连接关系不变；取消标记不在执行中的批次内重置。
`parallel.Options.cancellation` 为显式批次控制器。否则创建本地 token，并继承
`Options.search.cancellation`；`stop_on_match` 取消本地批次，不修改其父 token。

协作取消在输入块、候选扫描与行交付之间检查，正在执行的一次 matcher 查询或整块
解码可能完成后才检查。`Worker.searchPath` 对 token 取消返回 `Stats.stopped`。
自定义处理器若抛出 `error.Canceled`，函数将其视为外部取消，在 join 和释放工作者
后向外传播。取消和所有错误路径都先结束工作任务，再释放 matcher、工作区及分配器。

默认用 `std.Io.Mutex` 序列化调用者分配器的底层操作，使非线程安全分配器也可使用。
已确认线程安全的分配器可设置 `allocator_thread_safe = true`；CLI 的
`std.process.Init.gpa` 有这一保证。`Worker` 指针及 `Worker.allocator` 的包装器
只在该次调用内有效，返回后不能保留这些指针或仍依赖该包装器的对象。
`input.max_bytes` / `max_line_bytes` 可约束各工作者的输入存储。

## 自定义处理器与 CLI

`Processor.process(context, worker, index, path)` 可使用工作者的 matcher、工作区
和搜索选项，返回 `ProcessResult { stats, matched }`。不同工作者会同时进入处理器，
共享 context 的可变状态由调用者同步。CLI 使用该接口接入普通/JSON printer、
替换缓冲、逐文件统计，以及显式文件和遍历文件的 binary 策略。

CLI 支持 `-j N` / `--threads N`、`--sort=path/none` 和 `RIPGREP_THREADS`。
零线程表示自动选择；有效环境变量可提供自动模式的线程数，非法值会报错。
路径排序和单独 stdin 使用串行管线。未排序的并行输出按文件完成顺序写出，文件内的
记录和替换续行保持完整，不混入其他文件。

每个 CLI 工作者最多缓存 256 KiB 输出内容。超过此值后取得 stdout 锁，写出已经
缓存的内容并直接流式输出该文件，结束后释放锁。缓冲容量有常数因子的扩张，输入
和单条 JSON 记录仍受最长行或跨行输入范围影响。这样无需缓存整个大文件的输出。

普通上下文支持 `--context-separator`、空分隔符和 `--no-context-separator`。
串行 printer 的文件间分隔符计入后一个文件的统计；并行文件块的外部分隔符不计入
文件统计，并在 human stats 之前再插入一次。外部分隔符总以 LF 结束，内部/串行
分隔符使用搜索终止符。quiet 无统计时全局停止；JSON quiet 和 human stats
继续完成统计。关闭 stdout 的规则与源码审计见 [参考说明](parallel-reference.md)。

固定字面量和已编译的非折叠字面量集合，可在一次不可变输入中缓存各模式的下一位置；
缓存不保存在跨文件的工作区中，独立 `Matcher.find` / `findCaptures` 仍支持输入缓冲
复用。单一字面量的行内计数只扫描当前行；无输出、无匹配限额的候选统计将出现次数
和匹配行数合并为一次扫描。上下文、反选、二进制事件及回调仍使用相应事件路径。

## 动态目录发现

`parallel.searchRoots` 接受文件或目录根，遍历期间就调用各工作者的搜索处理器。
它复用相同的 `Worker` 和 `Processor`，动态编号表示发现顺序，不保存逐路径结果数组。
返回 `RootReport` 的完成数、失败数、发现数、匹配状态和观察到的队列占用；该值无需
`deinit`。已知路径且需要逐路径结果时继续使用 `searchPaths`。

```zig
const report = try zgrep.parallel.searchRoots(
    allocator, io, &.{"needle"}, roots,
    .{ .parallel = .{ .workers = 4 }, .queue_capacity = 64 },
    null,
);
std.debug.assert(report.completed <= report.discovered);
```

`RootOptions.walk` 复用 `walk.Options` 的过滤语义。`issues` 是可选 `walk.IssueSink`，
路径只在回调中有效；回调返回 false 请求全局停止，返回错误会在工作者 join 后传播。
普通文件搜索错误和 fatal 遍历错误计入 `failed`，规则警告仅通过回调报告。
`walk.Options.exclude_file` 接受 `zgrep.FileIdentity`，在普通过滤后排除同一设备/inode
的递归文件。`zgrep.file_identity.fromFile` / `fromPath` 复用 `fsz`；显式文件根和
stdin绕过这项排除。CLI仅对搜索模式的普通stdout磁盘文件自动设置，files模式和
普通pipe输出不设置。完整边界与实盘门禁见[身份过滤说明](stdout-identity.md)。
处理器接收的动态文件路径也只在该次回调内有效，需要保留时由处理器自行复制。

目录和文件任务共用 `std.Io.Queue`，默认最多 64 个待处理任务。满队列不阻塞生产者，
由当前工作者立即处理任务；没有额外线程启动时采用即时深度遍历。目录任务持有独立的
ignore 数组并共享不可变规则内容，保留 Git 边界和自己的祖先链。单个活跃目录的直属
entry 元数据仍随目录宽度增长，祖先与作用域随深度增长；此接口避免保留完整树的路径
和结果数组，不承诺任意目录形状下固定的总内存。

单独 stdin 使用一个工作者。混合 stdin 与其他根时，stdin 处理器通过专用锁独占，
目录和其他文件可并行搜索。CLI 按请求线程数决定输出及统计分隔符；`-j1` 动态遍历
直接使用串行 printer，多个工作者使用文件块缓冲。隐式 cwd 的显示路径不带 `./`，
显式 `.` 保留前缀；stdin 可读性按文件/管道/socket 判断。

CLI 有目录根时采用逐文件发现管线；排序强制一个工作者并按目录分量访问，
未排序允许并行发现与搜索。只有显式文件时保留既有管线。
编译程序跨工作者共享、跨批次持久工作池、真实冷缓存与其他平台仍属于后续工作，
完整目标见 [路线图](roadmap.md)。
