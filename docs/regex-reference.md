# Rust regex 参考与差分验证

目标参考是 `/home/passchaos/Work/ripgrep/target/release/rg`，版本为 `ripgrep 16.0.0 (rev 3e85c6c148)`。该构建没有 PCRE2。`Cargo.lock` 固定 `regex 1.13.2`、`regex-automata 0.4.19` 和 `regex-syntax 0.8.12`；实际可观察行为以工具中独立运行的 RG16 为准。

zgrep 的匹配继续复用同级 `regexz`，Unicode 属性和编码数据复用 `icuz`。原始模式在捕获名和 Unicode lowering 之前经过 [rust_syntax.zig](../src/regex/rust_syntax.zig) 的 scanner，排除 Rust 不接受、而 regexz 的 PCRE 模式可能接受的扩展，并检查转义的 Unicode scalar。它复用已有适配和编译流程，不完整解析重复、range、property 或捕获名；这些职责仍由现有适配器与 regexz parser/compiler 承担。Rust 合法的嵌套重复仍须保留。

[regex_differential.py](../tools/regex_differential.py) 复用 [differential.py](../tools/differential.py) 的进程执行、配置隔离、退出码、二进制 hash、输出比较和 JSON schema 校验，以及 [parallel_differential.py](../tools/parallel_differential.py) 的紧凑诊断格式。

## 必须保持的语义

RG16 的 `crates/regex/src/config.rs` 在 AST→HIR 时设置 `utf8(false)`，生成 matcher 时设置 `utf8_empty(false)`。Unicode 模式仍然决定字符类和边界语义，但输入是任意 bytes；局部 `(?-u:...)` 可以匹配非法 UTF-8，也可以从有效 Unicode scalar 的 continuation byte 开始匹配。空匹配、文件末尾和下一次查找的推进位置要在真实 bytes 上验证。

`crates/regex/src/config.rs::into_word` 给整个模式添加 `WordStartHalfUnicode` / `WordEndHalfUnicode`，或在 CLI `--no-unicode` 下使用对应 ASCII half boundary。模式内部的 `(?-u:...)` 不会改变外层 CLI `-w` 的 Unicode 设置。`-w '-2'` 可以匹配 `foo -2 bar`：half boundary 只检查外侧，模式两端无须是 word character。

Pinned `regex-automata 0.4.19` 的 `src/util/look.rs::is_word_start_half_unicode` 和 `is_word_end_half_unicode` 对外侧做 `decode_last` / `decode`。必须复现 `src/util/utf8.rs::decode_last` 的实际行为：从左侧末尾最多回看 4 bytes，跳过 continuation bytes 找候选起点，然后解码该后缀的第一个 scalar；它不要求这个 scalar 消耗整个后缀。因此，前面有可解码 nonword scalar 的 1–3 个 continuation bytes 仍可能满足左侧 half boundary。例如 `b' \x80foo '` 中，反向解码会返回空格，而不是把紧邻的 `\x80` 单独判为非法。回看范围内没有可解码起点时才拒绝；前面解码为 word scalar 时也拒绝。

右侧从匹配终点正向解码第一个 scalar；右侧起始 bytes 非法时，Unicode half boundary 返回 false。完整 scalar 内部的起点通常会使左侧解码不完整，终点会使右侧从 continuation byte 开始，都需要按真实解码规则处理。输入首尾的缺失外侧可以满足 half boundary。不能用“紧邻 byte 非法就一律拒绝”代替这套判断。

Unicode `\w` 包含 Alphabetic、Mark、Decimal_Number、Connector_Punctuation 和 Join_Control；ASCII `\w` 是 `[A-Za-z0-9_]`。PUA（包括 U+E000 和 U+F0000）保持其实际 Unicode 属性。任何内部 byte 指令标记都不能改变输入中自然存在的 PUA 的匹配行为。

Rust 的 POSIX 字符类始终从 ASCII 集合构造，例如 `[[:alpha:]]` 是 `[A-Za-z]`，不会直接扩展成 Unicode Alphabetic。Unicode 模式中的 `i` 仍然对这些 ASCII 集合做 Unicode simple case folding，因此 `(?i:[[:alpha:]])` 可以匹配与 ASCII 字母折叠等价的 `ſ` 和 `K`。ASCII 基础集合与 case folding 要分别保持；局部 byte 模式或 `--no-unicode` 使用 ASCII folding。

RG16 在 `RegexMatcherBuilder::build_many` 中按给定顺序合并模式，再统一编译捕获；短/长重叠、空分支、命名和编号捕获、替换均需要保留这个顺序。CLI 的 `-w/--word-regexp` 与 `-x/--line-regexp` 互相覆盖，最后出现的选项生效：`-x -w` 是 word，`-w -x` 是 whole line。库 API 直接把两个字段都设为 true 时，whole line 优先，使用 line anchor 包住整体 HIR，不额外加 word guard。`-U`、CRLF 和 NUL terminator 会影响可匹配的 bytes、anchors、上下文和输出计数，不能只比较匹配文本。

行选择与 printer 的 submatch 重搜是两个步骤。RG 的逐行 selection 可以在独立 line 上决定是否发出匹配事件；printer 的 `crates/printer/src/util.rs::find_iter_at_in_context` 保留此前 prefix，把 haystack 截到当前行去掉 terminator 后的末尾，再从该行的原始 offset 搜索。`\A` 因而可以让后续行被选中，但该行的 JSON `submatches` 为空；stats 中 matched_lines 与 matches 也可以不同。把每个 `event.bytes` 都当作独立 haystack 重搜会丢失这项区别。跨行原始查找使用当前 cursor 的后缀，printer 则保留完整上下文；输出还须裁剪到实际 sink/group 的行范围。

CRLF、裸 CR 和 physical EOF 分别处理。Printer 只有在原始 LF terminator 存在时，才一并去掉它前面的 CR；没有 LF 的末尾 CR 保留为输入 bytes。CRLF 的候选选择还可能观察 CR/LF 之间的空匹配，而 printer 去掉 CRLF 后找不到 submatch，所以 `--crlf -w '(?-u:)'` 可以选中 `b'a\r\n'`，同时 JSON `submatches=[]`。`-o` 在没有可输出 submatch 时保留原行 fallback，并省略不可用的 column。

空匹配在真实 bytes 上推进，紧接 consuming match 的空匹配按参考规则去重。Physical EOF 的零长度 submatch 不输出，也不进入 `--count-matches` 的 occurrence 计数；被移除的行 terminator 前的空匹配可以保留。这条规则同时适用于 search/count 和 printer 路径，例如无换行的 `b'fooX'` 用 `foo|$` 只计 1 次。NUL terminator 不改变默认 dot 排除 LF 的语义：`--null-data '.'` 在 `b'a\nb'` 中匹配 `a` 和 `b`。

Rust regex 的合法性和 `regexz` 支持的扩展不同。lookaround、backreference、atomic group、branch reset、条件分支、`\Q...\E`、`\K` 和递归扩展在本工具中均是应返回 2 的负例。`(?R)` 在 Rust 中是设置 CRLF 的有效 flag，并不是递归调用；递归负例使用 `(?0)`，有效语料单独覆盖 `(?Rm:^foo$)`。

参考源码位于本机 `/home/passchaos/Work/ripgrep/crates/regex/src/{matcher,config}.rs` 和 Cargo registry 中的 `regex-automata-0.4.19/src/util/look.rs`。公共语法说明见 [Rust regex syntax](https://docs.rs/regex/1.13.2/regex/#syntax)；本机源码、锁定版本和实际 oracle 输出共同确定本轮范围。

## 语料和比较

确定性语料组合以下行为，不筛除 zgrep 当前失败的模式：

| 范围 | 输入与可观察输出 |
| --- | --- |
| 局部 byte scope + 外层 Unicode `-w` | ASCII、Unicode word 邻居、PUA、非法 UTF-8、scalar 内 continuation、空模式；`-o/-n/-b/--column`、JSON、match count |
| Unicode / ASCII 恢复与切换 | `\w/\W`、Unicode property、class intersection/difference、ASCII POSIX 基础集合及 Unicode folding、`--no-unicode` 与局部 `(?u:...)` |
| 空匹配和 EOF | 空文件、单 LF、无终止换行、nullable pattern、`\A/\z`、非空匹配后空分支；JSON 和 count |
| 顺序多模式与捕获 | short/long first、empty first/last、全局数字/命名捕获、optional capture、混合 Unicode/bytes；原始输出、替换、JSON、count、stats、context |
| 行边界和 terminator | CLI `-x/-w` 最后覆盖、`-U`、CRLF/bare CR/physical EOF、NUL `--null-data`、跨行捕获与替换、上下文 |
| 无效 Rust regex | 语法、range、escape、property、重复 capture name、PCRE 扩展；plain、`-w`、JSON 的退出码和 stdout |

随机语料使用固定种子和深度不超过 3 的 grammar，组合字面量、字符类、连接、alternation、greedy/lazy quantifier、capture、anchor，以及嵌套 Unicode/ASCII scopes。每三个案例强制加入一个 byte scope 并启用外层 `-w`；还交叉 stdin、`-U`、CRLF、NUL、替换、JSON、count、context 和 stats。生成器不调用 Python `re` 判断匹配，Unicode property 只在有效 Unicode scope 中生成。

输入包括均匀任意 bytes、ASCII/Unicode/非法 bytes 混合片段、Unicode 两侧边界、全部 256 个 byte 的轮转、空/EOF 和多种 terminator。单个随机输入最多 2 KiB，模式嵌套和重复界限固定；`--random-cases` 增加组合数量，不改变已有案例的 seed 序列。

每个有效案例要求 RG16 返回 0 或 1，每个无效案例要求 RG16 返回 2。随后严格比较两端退出码和 stdout。timeout、oracle 拒绝生成的有效模式、两端 schema 错误、不同的原始 bytes 或 counters 都算失败，没有 ignore/xfail。stderr 的措辞和 executable name 不比较，但失败时完整保留其 base64。

普通输出直接比较 bytes；JSON 和 human stats 只删除 duration。JSON 复用完整的 UTF8ByteJson（`text` / canonical base64 `bytes`）校验，包括所有 record 字段、submatch 的原始行 byte range、replacement、各个 counters，以及 begin/match/context 的实际序列化字节数。原始 stdout hash 始终保留，因此 duration 以外的差异不会被归一化掉。

## 运行

先独立校验语料和比较器。`--self-test` 会在相同隔离环境和相同 bytes 输入下调用 RG16 两次，保留两个独立 subprocess 的结果，不读取或构建 zgrep 二进制：

```sh
python3 tools/regex_differential.py --self-test \
  --random-cases 300 --seed 20261215 \
  --output /tmp/zgrep-regex-oracle-self-test.json > /tmp/zgrep-regex-oracle-self-test.stdout
```

针对已构建的 zgrep 运行完整差分：

```sh
python3 tools/regex_differential.py \
  --zgrep zig-out/bin/zgrep \
  --rg /home/passchaos/Work/ripgrep/target/release/rg \
  --random-cases 1500 --seed 20261215 \
  --output /tmp/zgrep-regex-differential.json > /tmp/zgrep-regex-differential.stdout
```

诊断固定名称或种子中的单个案例。重复的 `--case` 按 OR 选择；筛选之前仍生成全部案例，因此 random index 不变：

```sh
python3 tools/regex_differential.py --case scope-continuation-unicode-word
python3 tools/regex_differential.py --random-cases 1500 --seed 20261215 \
  --case random-00417 --timeout 5 --output /tmp/zgrep-regex-case.json
```

默认包含全部确定性案例和 300 个随机案例。`--random-cases 0` 只运行确定性语料。每个 subprocess 有独立 `--timeout`。工具退出码为 0（全部通过）、1（语义/合法性差分失败）或 2（工具、版本、source/binary 完整性错误）。RG 必须为 16.x；`--rg` 可以指定其他位置的 RG16 二进制。

## 报告与复现

报告沿用 `schema_version`、`suite_version`、`executables`、`versions`、`cases`、`summary` 和 `success`。`failures` 是案例名称列表，详细失败只在 `cases` 中保留一次；成功记录保存 hash 和必要的计数校验，避免重复大量输出。失败记录的 `input.base64` / `input.hex` 和两端 `stdout_base64` / `stderr_base64` 是原始 bytes，临时语料目录删除后仍可恢复。

例如从报告复现一个失败，用报告中的 executable、common args 和 case args 恢复原调用：

```sh
python3 - /tmp/zgrep-regex-differential.json <<'PY'
import base64, json, pathlib, subprocess, sys, tempfile
report = json.load(open(sys.argv[1]))
case = next(item for item in report['cases'] if not item['passed'])
data = base64.b64decode(case['input']['base64'])
with tempfile.TemporaryDirectory(prefix='regex-repro-') as temporary:
    root = pathlib.Path(temporary)
    stdin = case['input']['kind'] == 'stdin'
    if not stdin:
        path = root / case['input']['path']
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data)
    sys.path.insert(0, 'tools')
    from differential import isolated_environment
    environment = isolated_environment(root)
    environment.pop('RIPGREP_THREADS', None)
    for name in ('rg', 'zgrep'):
        result = subprocess.run([report['executables'][name]['path'],
                                 *report['common_args'], *case['args']],
                                cwd=root, env=environment, input=data if stdin else None,
                                capture_output=True, timeout=15)
        print(name, 'exit', result.returncode, 'stdout', repr(result.stdout),
              'stderr', repr(result.stderr))
PY
```

两端 executable 在开始和结束分别计算 SHA-256，运行中变化会返回 2。source manifest 对 zgrep、regexz、icuz 的 `.zig` 源文件和 build 文件，以及 ripgrep 的 `.rs` / Cargo 文件计算开始和结束 hash；同时覆盖工具和复用的两个比较器。manifest 变化会保存具体路径和前后 file hash，并返回 2。`--zgrep-source-root` / `--rg-source-root` 可以指向相应 checkout，regexz 和 icuz 按 zgrep sibling 路径读取。

Source 完整性说明这次运行期间源码是否变化；它不能证明指定二进制来自这些源码。功能修改须先落盘并构建，再用相应新二进制的报告判断实现。RG16 双调用自检只证明固定语料、合法性分类和比较流程自洽；有限差分语料的通过不能替代完整 Rust regex 兼容性证明。这套工具不运行构建或性能基准。本文档不在 source manifest 的文件范围内。
