# 公共输出接口

`zgrep.printer` 提供 `Standard`、`Json`、`Replacement`、`Replacer`、`Matches`、
`Statistics` 和 `Counting`。CLI 使用同一套接口完成普通输出、`-r`、`--json`
和 `--stats`，库调用者可以将输出写入任意 `*std.Io.Writer`。

捕获复用 `regexz.Captures`；JSON 序列化、UTF-8 判断和 base64 复用 Zig 标准库。
替换模板的美元引用语法与 `regexz.expandMatch` 的 PCRE 语法不同，因此模板适配
保留在 zgrep。参考审计见 [printer-reference.md](printer-reference.md)。

## 捕获与替换

```zig
var matcher = try zgrep.Matcher.init(allocator, &.{ "(foo)", "(?P<bar>bar)" }, .{});
defer matcher.deinit();
var replacement = try zgrep.printer.Replacement.init(allocator, "$1/${bar}/$0");
defer replacement.deinit();
if (try matcher.findCaptures("bar", 0)) |capture| {
    try writer.writeAll(try replacement.expand(capture)); // /bar/bar
}
```

`findCaptures(input, from)` 保持最左起点和模式顺序；group 0 是整个匹配，其余编号
按多个模式的显式捕获累计。非获胜模式和未参与的捕获返回 `null`。
`captureCount()` 不包含 group 0；`groupIndex`、`groupName` 和 `namedGroup`
使用原始名称。跨模式重复名称在初始化时拒绝。

捕获视图借用输入与 matcher 存储，有效至下一次 matcher 搜索或 `deinit`，必须在
下一次搜索前完成展开或复制。`Replacement.expand` 的结果借用缓冲区，有效至
下一次展开；`appendExpanded` 可直接写入调用者的 writer。

模板支持 `$0`、`$1`、`${1}`、`$name`、`${name}` 与 `$$`。不存在的引用展开为空，
不完整引用保留原字节，反斜线保持字面意义。无花括号引用按最长 ASCII 名称解析，
所以 `$1x` 表示名称 `1x`，`${1}x` 才表示捕获 1 后接 `x`。

matcher 接受带句点或方括号的捕获名称，公开查询保留原名；替换模板仍使用 ASCII
引用语法，所以 `${name.part}` 保留字面内容。局部 `(?-u:...)` 与 `--no-unicode`
支持字节 atom、字符类、ASCII 折叠、边界及嵌套 Unicode 恢复。
生成的byte atom已通过来源标记与天然Unicode范围区分，显式PUA literal与类不再发生marker冲突。
原始非 fixed-string 模式按 Rust 语法校验；lookaround、backreference、conditional、
atomic 等 PCRE 源语法返回 `InvalidRegex`。内部适配器继续复用 regexz 的指令和
Unicode 数据，支持局部字节模式与外层 Unicode 词边界组合。

`Replacer.renderLine` 使用去掉终止符的单行上下文，再保留原始终止符。
`renderEvent` 使用搜索事件携带的前文重新查找，保留捕获的 buffer 绝对坐标。
`renderRange` 在完整输入中搜索，要求消费匹配完全落在指定范围内。
返回 `View.bytes`、替换后相对 `spans` 与原始绝对 `original_spans`，
`source_offset` 标明源范围起点；这些视图有效至下一次 render 或 `deinit`。

## 搜索 sink

```zig
var printer = zgrep.printer.Standard{
    .writer = writer,
    .options = .{ .line_number = true },
    .path = "example.txt",
    .filename = true,
    .matcher = &matcher,
};
const searcher = zgrep.Searcher.init(allocator, .{});
const stats = try searcher.searchSlice(&matcher, input, .{
    .context = &printer,
    .emit = zgrep.printer.Standard.emit,
});
try printer.finishBinary(stats.binary_offset);
```

替换输出设置 `Standard.replacer`，统计设置 `Standard.options.statistics`。
普通行事件的 `matching: ?zgrep.MatchContext` 保存借用的源 buffer 和行起点。
`Iterator.initEvent` 从原起点查找，并保留行前 prefix，所以 `\A` 不会在每行重置。
Searcher 仍独立选择每行；一行被选中后，printer 可能得到零个有效 submatch，
此时标准输出使用原行，JSON 输出空 `submatches`。事件、buffer 和捕获都只在回调内有效。
跨行搜索时，设置一致的 `options.search`，并在搜索期间保留完整解码输入于
`Standard.input`。printer 的匹配统计包含限额后的匹配上下文，
`bytes_searched` 来自 searcher 的 finish 统计。

JSON sink 通过 `Json.init(allocator, writer, path, options)` 构造，null path 输出
JSON null。设置 `options.matcher`；跨行时另设置 `multiline` 和 `full_input`，
后者保留至搜索完成。搜索成功后调用 `finish(stats, elapsed_ns)`，将 `json.stats`
通过 `Statistics.add` 汇总，再调用 `Json.writeSummary(writer, aggregate, total_ns)`。
读取失败时跳过该文件的 finish，已写出的 begin/match 不会被撤销。

JSON 按需输出 begin，保留原始行和偏移，替换只增加 submatch 的 replacement
字段。每个字节字段独立选择 UTF-8 text 或带 padding 的 base64 bytes。
跨行组按实际跨行 submatch 分割记录；quiet 保留完整统计并省略逐文件记录。

JSON `bytes_printed` 累计 begin/match/context 的序列化长度，包含 LF，排除 end
和 summary。普通输出可通过 `Counting` 包装已有 writer 累计接受的字节，
它不增加独立缓冲。耗时由调用者传入，库不绑定某一种时钟。
