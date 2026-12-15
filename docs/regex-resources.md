# 大输入正则语义与资源矩阵

[regex_resources.py](../tools/regex_resources.py) 是独立的有限输入门禁，补充 [regex_differential.py](../tools/regex_differential.py) 的 2096 个小输入案例。它不修改后者的默认语料，也不运行构建或性能基准。参考是 `/home/passchaos/Work/ripgrep/target/release/rg` 的 Rust engine，要求 RG16。

工具复用现有 `Case`、`run`、配置隔离、bytes 比较、完整 JSON schema/UTF8ByteJson/counters 校验、binary hash，以及 `regex_differential` 的 source manifest。每个案例还用生成输入的独立 literal/count oracle 检查两端；生成器和 oracle 都不解析 regex。

## 默认矩阵

默认 seed 为 `20261215`，大小为完整的 1 MiB 和 4 MiB。共 596 个案例：520 个完整计数扫描和 76 个额外输出探针；两种大小合计 28 份输入、70 MiB。所有案例分别运行 file 和 stdin。每个 child 默认 timeout 30 秒，timeout、RC2、signal、错误输出或错误计数都算失败，没有 ignore/xfail。

| 输入 | 语义覆盖 | 完整扫描与可控输出 |
| --- | --- | --- |
| tokens：短行 / 单长行，稀疏 / 密集 / absent | literal、局部 byte scope + Unicode `-w`、局部 `(?u:...)` 恢复、Unicode 词、非法 UTF-8 byte、顺序多模式和命名捕获 | 每个组合都运行 `-c` 和 `--count-matches`；另外运行受控 `-o -m1`、捕获替换和 JSON |
| runs：短行 / 单长行，稀疏 / 密集 / absent | greedy/lazy nested repetition、greedy/lazy nullable nested repetition | 所有组合都运行完整 `-c` 和 `--count-matches`，包括百万级 empty match 枚举 |
| continuous runs：单长行、密集 | 整个 1/4 MiB 是一个连续 `x` run，nested repetition 的 consuming span 可以覆盖整个输入 | 四种 nested 模式都运行完整计数，保留长 run 的实际工作量 |
| byte absence：单长行、任意高 bytes，无相邻 ASCII whitespace | `(?-u:\s(?m:\s))` + 外层 Unicode `-w`，完整的无匹配 byte-scope 扫描 | 完整 count、JSON、`-o -m1`；由于没有合法 body candidate，这些调用都需要找到输入末尾 |

普通 tokens/runs 输入以 128-byte 块生成。短行的每块以 LF 结束，单长行的块以空格结束。固定 seed 生成 32 份噪声块；噪声使用不会意外形成 token 或 lowercase run 的 ASCII bytes。稀疏输入在 seed 选出的四个块中放 payload，密集输入每块都有 payload，absent 不放 payload。tokens 的 payload 包含两个 `needle7`、一个 `猫`、自然 PUA、其他 Unicode scalar 和独立的 `\xFF`；它们之间保留明确的分隔。

absent 表示 payload 不存在。普通 literal、word 和 consuming run 模式因此无匹配；nullable 模式仍然需要枚举全部合法 empty positions，不能把它们当成无工作量案例。

continuous 输入全部为 `x`，长 consuming run 没有被拆成短段。byte-absence 输入用 seed 生成任意高 bytes，每 128 bytes 只放一个独立空格，排除 LF/NUL 和相邻 ASCII whitespace。生成后，oracle 在原始 bytes 上独立验证这一不变量。

## 独立 oracle

原始输入使用 `bytes.count` 统计 `needle7`、`猫`、`\xFF` 和 `x`。输入生成参数与这些计数交叉核对；多模式的总计数为两个 token 模式的计数之和。短行的 selected line 数来自每个 payload 的独立计数，单长行则为 0 或 1。

| 模式 | `--count-matches` 的独立预期 |
| --- | --- |
| `needle7`、`(?-u:needle7)`、`(?-u:needle(?u:7))` | 原始 bytes 中 `needle7` 的次数 |
| `(?u:猫)` + `-w` | `猫` 的次数 |
| `(?-u:\xFF)` + `-w` | payload 中独立 `\xFF` 的次数 |
| `(?P<head>needle)(?P<digit>7)`，随后 `(?u:(?P<cat>猫))` | `needle7` 与 `猫` 次数之和，保持模式顺序和全局捕获编号 |
| `(?:(?:[xyz]+)+)+` | 普通输入的 consuming run 数；continuous 输入为 1 |
| `(?:(?:[xyz]+?)+?)+?` | `x` byte 数，每次 lazy match 消耗一个 byte |
| `(?:(?:[xyz]+)*)*` | 普通输入为输入 bytes 减 `x` bytes；continuous 输入保留一次 consuming match |
| `(?:(?:[xyz]+)*)*?` | 输入 byte 数，保留全部 empty match 工作量 |
| `(?-u:\s(?m:\s))` + `-w` | 0；独立 byte oracle 确认不存在相邻 ASCII whitespace |

普通 run 块在 consuming run 后都有非 `x` bytes，因此 greedy nullable 的 consuming match 与紧随其后的 suppressed empty match 可以独立计数。continuous 的 consuming match 到达 physical EOF，预期单独处理。这些规则由 RG16 双调用自检再次验证；RG 拒绝合法模式或与独立 oracle 不一致时，同样判失败。

普通 stdout 按原始 bytes 比较。JSON 复用完整字段、UTF-8/text 或 canonical base64/bytes、submatch 原始 byte range、replacement、所有 counters 和实际 begin/match/context 序列化 bytes 校验，只移除 duration。JSON 的 matches 与 matched_lines 还独立核对生成输入的预期；替换输出按全局 captures 独立生成预期。

## 输出与资源边界

完整 `-c` / `--count-matches` 是每个 density/layout 的必要门禁，输出一个整数而保留全输入匹配工作量。`-o -m1` 和 dense-short JSON 的 `-m1` 是额外的首个匹配行探针，不代替任何完整扫描。

`-m1` 限制匹配行数：密集的单长行仍然包含全部 occurrences，会产生大量 stdout。因此其 consuming 输出由完整 counts 验证；matched JSON 使用短行，长行的 JSON 使用真正无匹配输入。稀疏单长行的 only-match/capture 输出仍保留全部四处 payload。模式和输入布局在运行前固定，不根据 zgrep 的结果减小工作量。

本矩阵的资源上界由有限输入大小、固定 grammar 深度、单 child timeout 和输出规划组成。报告保存退出状态及 timeout 判定，不报告吞吐、运行时排名或 peak RSS；需要独立 RSS/地址空间证据时，可使用已有 [stream_memory.py](../tools/stream_memory.py) 的相应门禁。

## 运行

先用两个独立 RG16 subprocess 校验全部默认矩阵：

```sh
python3 tools/regex_resources.py --self-test \
  --output /tmp/zgrep-regex-resources-rg-selfcheck.json \
  > /tmp/zgrep-regex-resources-rg-selfcheck.stdout
```

用已构建的 zgrep 运行同一矩阵。默认路径是上一轮冻结的 `/tmp/zgrep-rust-pattern-final`；可以显式指定实际二进制：

```sh
python3 tools/regex_resources.py --zgrep zig-out/bin/zgrep \
  --sizes-mib 1,4 --seed 20261215 \
  --output /tmp/zgrep-regex-resources.json \
  > /tmp/zgrep-regex-resources.stdout
```

筛选案例只改变执行集合，不改变输入 recipe、seed、块内容或 sparse 位置。重复 `--case` 按 OR 匹配，`--sizes-mib` 支持显式的 1..64 MiB 整数大小：

```sh
python3 tools/regex_resources.py --self-test \
  --case tokens-sparse-lines-1m-literal-count-matches
python3 tools/regex_resources.py --zgrep /tmp/zgrep-rust-pattern-final \
  --case byte-absence-absent-long-4m --timeout 30 \
  --output /tmp/zgrep-regex-resource-case.json
```

工具退出 0 表示全部选中案例及完整性校验通过，1 表示语义或资源失败，2 表示版本、工具、source/binary 完整性错误。

## 报告与无损恢复

`inputs` 为每个 subject 只保存一份完整输入 hash、byte 数、generator version、seed、family/layout/density/size 和独立 counts。成功和失败案例都引用该 subject；报告不复制 MiB 输入的 base64。原输入可以由相同 generator version 和 recipe 重建，再核对完整 SHA-256。

失败 stdout/stderr 小于等于 64 KiB 时保留原始 base64，超过时存成一次性的 gzip artifact，并记录原始 bytes/hash。Artifacts 以原始内容 SHA 命名，同样的错误输出只保存一份；指定 `--output` 时位于该报告的 `.artifacts` 目录，否则位于 `/tmp/zgrep-regex-resource-artifacts`。较大的 JSON 失败保留校验信息和原始 artifact，不重复嵌入含大输入的 normalized records。

恢复一个失败的完整输入：

```sh
python3 - /tmp/zgrep-regex-resources.json <<'PY'
import hashlib, json, pathlib, sys
sys.path.insert(0, 'tools')
from regex_resources import generate
report = json.load(open(sys.argv[1]))
case = next(item for item in report['cases'] if not item['passed'])
subject = report['inputs'][case['input']]
data = generate(subject['recipe'])
assert len(data) == subject['bytes']
assert hashlib.sha256(data).hexdigest() == subject['sha256']
pathlib.Path('/tmp/regex-resource-repro.dat').write_bytes(data)
print(case['name'], case['args'])
PY
```

然后用报告中的 executable、common_args 和 case args 复现。file 案例把最后一个输入路径替换为恢复文件；stdin 案例保留 `-` 并重定向恢复文件。两端都要使用相同隔离环境。gzip 输出 artifact 可通过 `gzip.decompress` 恢复，核对记录的原始 byte 数和 hash。

两端 binary 与 zgrep/regexz/icuz/ripgrep source manifest 在开始和结束分别 hash，新增工具本身也单独 hash。任何 source/binary/tool 变化都返回 2 并保存具体变化。`--zgrep-source-root` 与 `--rg-source-root` 可以指向相应 checkout；regexz/icuz 为 zgrep sibling。完整性说明运行期间是否变化，不证明指定 binary 的构建来源。文档不在 source manifest 中。
