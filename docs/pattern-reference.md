# RG16 模式来源与 stdin 参考

`tools/pattern_differential.py` 验证 `-e/--regexp`、`-f/--file`、`-f -` 的模式收集、路径分配和提前退出行为。参考二进制固定为本机 `/home/passchaos/Work/ripgrep/target/release/rg`，工具要求其 `--version` 为 ripgrep 16.x。所有比较使用 `--color=never --no-heading --threads=1 --sort=path`，不运行构建或性能基准。

## 来源、顺序与去重

RG16 的 `crates/core/flags/hiargs.rs::Patterns::from_low_args` 按 argv 中 `PatternSource` 的顺序处理 `-e`、文件和 stdin。每个文件内的行保留顺序。模式按完整字符串去重，第一次出现的位置保留；不会先收集所有 `-e` 再追加所有 `-f`。重叠匹配、编号捕获、命名捕获和 replacement 都能观察到这个顺序。

例如文件 `patterns/abc` 为 `abc\n`，stdin 为 `a\n`，搜索文件为 `abc\nfoo\n`：

| 模式参数 | `-o` 输出 bytes |
| --- | --- |
| `-f patterns/abc -e ab -f -` | `abc\n` |
| `-f - -e ab -f patterns/abc` | `a\n` |
| `-e ab -f patterns/abc -f -` | `ab\n` |

只要整次命令出现任何 `-e` 或 `-f`，所有 positional 参数都作为路径，包括出现在来源参数之前的参数。`foo -e bar` 搜索路径 `foo`；`foo -f patterns/bar` 和 `foo -f -` 同样处理。没有显式来源时，搜索模式才取自第一个 positional。`--files` 中的所有 positional 都是路径，例如 `foo --files -f missing` 列出 `foo`。多个显式路径保持 argv 顺序；`--sort=path` 对每个目录的遍历结果排序。

## 模式文件的 bytes

`crates/cli/src/pattern.rs::patterns_from_reader` 通过 `bstr::io::BufReadExt::for_byte_line` 读取行，并逐行做严格 UTF-8 校验。非法 bytes、截断 scalar、UTF-16 BOM 在文件和 stdin 中都返回 2，即使启用了 `-F`、`--no-unicode` 或 `-m0`。错误诊断包括来源、行号和非法 bytes 的位置；原始诊断在失败报告中保留。

行拆分只删除末尾 LF 和紧贴 LF 的一个 CR。`foo\r\r\n` 形成 `foo\r`；无终止 LF 的 `foo\r` 保留 CR。文件内部的 CR 保留。UTF-8 BOM 是模式的一部分，文件开头与后续行的 BOM 都保留，不进行编码探测或解码。空文件提供零个模式，单个 LF 提供一个空模式，空行保留，最后一行无需 LF。

零个模式的普通搜索返回 1。`-v` 下仍然搜索，所有行都满足反向选择；其他 `-e` 提供的模式也仍然有效。空模式与零个模式有不同的结果，语料分别覆盖。

## stdin 与提前退出

`-f -` 读取 stdin 后标记 stdin 已消费，空 stdin 也会标记。如果没有显式路径，RG16 随后搜索 cwd；隐式 cwd 输出路径省略 `./`，显式 `.` 保留 `./`。因此 `-e bar -f -` 配合空 stdin 仍搜索 cwd 中的 `bar`；`-v -f -` 配合空 stdin 能直接观察到 cwd 的所有行。

| 调用条件 | RG16 行为 |
| --- | --- |
| 重复 `-f -`，包括第一次 stdin 为空 | 返回 2，stdin 已消费 |
| `-f -` 同时指定搜索路径 `-` | 返回 2，模式来源与搜索 stdin 冲突 |
| `-m0` 加不存在的模式文件、目录来源或非法 UTF-8 来源 | 仍读取、验证来源，返回 2 |
| `-m0` 加重复 `-f -` 或显式搜索 `-` 冲突 | 仍处理 stdin 状态和路径参数，返回 2 |
| `-m0` 加无效 regex，如 `-e '['` 或 stdin 中的 `[` | 跳过 regex 编译，返回 1，stdout 为空 |
| `-m0` 加不存在的搜索目标 | 跳过搜索目标的遍历与读取，返回 1 |
| `--files` 加无效 regex、不存在/非法 UTF-8 模式文件、重复 `-f -` | 跳过模式收集与 regex 编译，正常列路径 |
| `--files -f - -` 或 `--files -f - -f - -` | 列出 `<stdin>\n`，返回 0 |

`--files` 跳过的是模式收集阶段。参数解析仍先执行：Unix argv 中 `-e` 的值如果不是 UTF-8，包含 `--files` 和 `-m0` 的命令仍返回 2。模式文件路径可以按平台路径表示；本轮 UTF-8 来源案例验证的是文件内容。`-m0 --json` 提前退出没有 JSON summary，因此这些案例比较原始空 stdout；实际产生 JSON 的案例始终走完整 schema 校验。

参考源码位于本机 `/home/passchaos/Work/ripgrep/crates/core/flags/hiargs.rs` 的 `Patterns` / `Paths` 和 `matches_possible`，`crates/cli/src/pattern.rs` 的 reader / UTF-8 转换，以及 `crates/core/main.rs::run` 的搜索提前退出。去除 CR/LF 的规则来自锁定的 `bstr 1.14.0`，不是对模式字符串做通用 whitespace trim。

## 差分语料与校验

确定性语料覆盖交错来源、文件内顺序、首重复保留、捕获与 replacement、空/EOF/BOM/CRLF、非法 UTF-8、stdin 消费和冲突、`--files` / `-m0`、晚出现的来源参数，以及 cwd 输出路径。Unix 额外覆盖非法 UTF-8 argv。工具使用现有 `Case`、`run`、隔离环境、bytes 比较和 JSON 校验接口；不使用 Python regex 推导结果，也没有 ignore/xfail。

每个 subprocess 显式传入有限 bytes stdin，包括 `b''`；从不继承宿主 stdin。模式文件在临时 cwd 的同级目录，隔离 HOME/XDG/Git 配置在父目录，隐式 cwd 只搜索指定的测试文件。每个参考调用必须满足手写退出码预期；顺序、CR/BOM、路径显示和 stdin 关键案例还检查手写 stdout 或参考诊断 marker。随后严格比较两端退出码和 stdout。timeout、参考预期错误、JSON schema 错误和 bytes 差异均为失败。

JSON 复用 `tools/differential.py::json_comparison`，检查 UTF8ByteJson 的 `text` / canonical base64 `bytes`、所有 record 字段、submatch 的行 byte range、replacement、计数和实际序列化字节数；只删除 duration。`tools/parallel_differential.py::validation_description` 缩减成功报告，失败时保存完整校验内容。stderr 措辞和 executable name 不做两端相等比较。

## 运行与复现

先做双 RG 自检，验证语料预期和比较接口。`--self-test` 在两端独立调用同一个 RG16，报告仍保留 `rg` / `zgrep` 两个键；这时 `executables.zgrep.path` 也是 RG16：

```sh
python3 tools/pattern_differential.py --self-test \
  --output /tmp/zgrep-pattern-oracle-self-test.json \
  > /tmp/zgrep-pattern-oracle-self-test.stdout
```

对已构建并冻结的 zgrep 做完整比较：

```sh
python3 tools/pattern_differential.py --zgrep zig-out/bin/zgrep \
  --rg /home/passchaos/Work/ripgrep/target/release/rg \
  --output /tmp/zgrep-pattern-current.json \
  > /tmp/zgrep-pattern-current.stdout
```

可重复传入 `--case`，按名称子串 OR 筛选；仍生成完整语料，报告保存完整 fixture。每个 subprocess 有独立 `--timeout`，默认 15 秒：

```sh
python3 tools/pattern_differential.py --case stdin-conflict --case files-explicit-stdin \
  --timeout 5 --output /tmp/zgrep-pattern-selected.json
```

报告沿用 `schema_version`、`suite_version`、`executables`、`versions`、`cases`、`summary` 和 `success`。所有 fixture、每个案例的 stdin 和 argv bytes 都无损保存，包括成功案例；fixture 中的 `path_base64` 和案例 `args_base64` 可保留 Unix 非 UTF-8 bytes。base64 和 hex 记录输入本身，SHA-256 标识其内容。失败两端额外保存完整 `stdout_base64` / `stderr_base64`，临时目录删除后仍可复现。

下面从 JSON 恢复全部输入和第一个失败的两端调用。没有失败时选择第一个案例：

```sh
python3 - /tmp/zgrep-pattern-current.json <<'PY'
import base64, json, os, pathlib, subprocess, sys, tempfile
report = json.load(open(sys.argv[1]))
case = next((item for item in report['cases'] if not item['passed']), report['cases'][0])
with tempfile.TemporaryDirectory(prefix='pattern-repro-') as temporary:
    root = pathlib.Path(temporary)
    for fixture in report['fixtures']:
        path = root / os.fsdecode(base64.b64decode(fixture['path_base64']))
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(base64.b64decode(fixture['base64']))
    sys.path.insert(0, 'tools')
    from differential import isolated_environment, case_environment
    environment = isolated_environment(root)
    environment.pop('RIPGREP_THREADS', None)
    environment = case_environment(environment, case['env'])
    arguments = [os.fsdecode(base64.b64decode(value)) for value in case['args_base64']]
    for name in ('rg', 'zgrep'):
        result = subprocess.run([report['executables'][name]['path'],
                                 *report['common_args'], *arguments],
                                cwd=root / case['cwd'], env=environment,
                                input=base64.b64decode(case['stdin']['base64']),
                                capture_output=True, timeout=15)
        print(name, 'exit', result.returncode, 'stdout', repr(result.stdout),
              'stderr', repr(result.stderr))
PY
```

工具退出码为 0（全部通过）、1（预期或语义差分失败）、2（工具、版本或完整性错误）。零个筛选结果明确返回 2。两端 executable 和本脚本及复用的两个比较器在开始/结束计算 SHA-256；运行中变化使报告失效并返回 2。调用者负责冻结并构建待验收源码；这些 hash 不能证明指定二进制来自当前 checkout。双 RG 自检证明这组有限语料和比较流程自洽，完整差分用于这组模式来源行为的验收。
