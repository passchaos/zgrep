# 一般正则的大输入基准

[regex_resource_benchmark.py](../tools/regex_resource_benchmark.py) 对固定完整输入运行 `--count-matches`：默认 `rg/zgrep` 两组；提供 `--before` 后为 `rg/new/before` 三组，同时比较新版本与 RG16 和修改前的冻结版本。默认 4 MiB、CPU4、每组 7 个正式样本（至少 5 个）、2 个 warmup。它不构建二进制，也不修改 [regex_resources.py](../tools/regex_resources.py) 的 596 例矩阵或 [regex_differential.py](../tools/regex_differential.py) 的 2096 例矩阵。

输入、facts、resource cases 与独立 oracle 直接复用 `regex_resources.generate/input_facts/matrix/oracle_validation`；代码中把 `matrix` 导入为 `resource_cases`。CPU 校验、隔离环境、正式测量 runner、两组交替顺序与统计直接复用 `parallel_benchmark`，source manifest 复用 `regex_differential`。工具没有另一份 regex parser 或 count oracle。

## 固定场景

默认 40 个 file/stdin 场景，共六份 4 MiB 输入、24 MiB。每个场景使用完整 `--count-matches`，没有 `-m1`、quiet 搜索或输出截短。

| 场景 | 输入与模式 | file/stdin 数量 |
| --- | --- | --- |
| byte scope + Unicode `-w` | `(?-u:needle7)`，单长行 sparse/dense/absent | 6 |
| mixed Unicode scope | `(?-u:needle7\|(?u:猫))` + `-w`，单长行 sparse/dense；复用 literal union 的 count oracle | 4 |
| Unicode `-w` | `(?u:猫)` + `-w`，单长行 sparse/dense | 4 |
| invalid byte `-w` | `(?-u:\xFF)` + `-w`，单长行 sparse/dense | 4 |
| 多模式 captures | `(?P<head>needle)(?P<digit>7)` 与 `(?u:(?P<cat>猫))`，单长行 sparse/dense | 4 |
| nested greedy/lazy/nullable | 资源矩阵的四种 nested 模式，普通 dense 长行和整个 MiB 的 continuous run | 16 |
| 任意 byte absence + `-w` | `(?-u:\s(?m:\s))` + `-w`，含任意高 bytes 的单长行，无相邻 ASCII whitespace | 2 |

`sparse` 保留原生成器的四处 payload；`dense` 保留每个块的 payload；continuous 输入整个为 `x`。`absent` 和 byte absence 保留完整无匹配扫描。输入的 seed、generator version、family/layout/density/shape/size 和完整 hash 进入报告。`--case` 只筛选场景，不改变 recipe、sparse 位置、原输入或 count 预期。

多模式 captures 的独立预期来自输入中 `needle7` 和 `猫` 的 literal counts。mixed scope 使用同一个 literal union，直接复用它的 oracle。greedy/lazy/nullable counts 也全部复用已自检的资源矩阵规则。

## 验证先于测量

全部选中场景先对每个执行组做一轮无计时验证。每次调用都检查退出码、timeout、原始 stdout bytes、独立 count oracle；stdin 还检查 producer 是否传完全部 bytes 并结束线程。before 必须完成完全相同的输入和计数任务；它的错误计数与错误退出码同样会拒绝整轮。任何场景失败，整轮都不会开始 warmup 或正式计时。

因此，遇到 RegexLimitExceeded、timeout、RC2 或错误计数的旧预算拒绝版本不构成有效性能基线。不能把其提前失败时间与成功完成整个匹配任务的 RG 时间比较。失败报告保留原始退出状态、stderr、stdout，以及可重建的完整输入。

正式 warmup 和每个测量样本也重复同样验证；失败会终止后续计时，保存此前所有样本并将 `performance_valid` 设为 false。已完成且语义正确的负样本不会被剔除：如果 zgrep median 比 RG 慢，场景的 `negative_findings` 保存 slower percent。

只有所有选中场景、样本和完整性门禁都通过，才计算每组全部 raw samples 的 median/min/max 和 MiB/s。原 `zgrep_over_rg`、`speedup_rg_over_zgrep` 字段始终表示 new/RG；三组时 `performance.zgrep` 为 `performance.new` 的兼容 alias，实际 `groups/executables` 仍恰好为 `rg/new/before`。

三组额外记录 `new_over_before = new median / before median`、`speedup_before_over_new = before median / new median`。`negative_findings` 保持 new 相对 RG 的负结果；`negative_findings_before` 独立保存 new 相对 before 的负结果。Raw samples 始终完整保留，报告没有跨不同场景拼成的总体分数。

## 无计时模式

`--self-test` 强制所有组调用 RG16，自动启用无计时验证；加 `--before` 后可以运行 RG/RG/RG 三组。`--verify-only` 对实际指定的两组或三组做相同验证。两种模式均不调用 `parallel_benchmark.run`，没有 warmup、正式 samples、seconds、throughput 或 speedup 字段，`performance_valid=false`、`timed_samples=0`。

无计时验证使用现有 `differential.run`，继承固定 CPU affinity，并丢弃其内部 duration 诊断。每组仍是独立 subprocess，使用相同完整输入和相同 oracle。stdin 仍使用完整 pipe producer，因此自检也覆盖正式测量的 stdin 传输路径。

```sh
python3 tools/regex_resource_benchmark.py --self-test --before \
  --zgrep-source-root /tmp/zgrep-native-v2-freeze-ubsfdzu8/zgrep \
  --before-source-root /tmp/zgrep-native-v2-freeze-ubsfdzu8/zgrep \
  --output /tmp/zgrep-regex-resource-benchmark-selfcheck.json \
  > /tmp/zgrep-regex-resource-benchmark-selfcheck.stdout
```

上例使用本轮已有的冻结 checkout，避免并发 Native source 修改影响完整性。其他机器或后续轮次应将 `--zgrep-source-root` 指向当次冻结 checkout。它仍是工具与 oracle 自检，不测量或证明该 checkout 的 zgrep 性能。

不传 `--before` 则保持原来的 RG/RG 两组自检。三组自检可以省略 before 的 binary 值；实际比较必须同时提供 `--before BINARY` 与该版本自己的 `--before-source-root`。

Native 二进制及其源码冻结后，先做实际两组的无计时验证：

```sh
python3 tools/regex_resource_benchmark.py \
  --zgrep /tmp/zgrep-native-final --verify-only \
  --before /tmp/zgrep-native-final-v2 \
  --before-source-root /tmp/zgrep-native-v2-freeze-ubsfdzu8/zgrep \
  --cpu 4 --size-mib 4 \
  --output /tmp/zgrep-native-resource-verify.json \
  > /tmp/zgrep-native-resource-verify.stdout
```

## 正式测量

正式测量必须显式提供新冻结的 `--zgrep`，工具不会默认使用旧预算拒绝版本：

```sh
python3 tools/regex_resource_benchmark.py \
  --zgrep /tmp/zgrep-native-final \
  --before /tmp/zgrep-native-final-v2 \
  --before-source-root /tmp/zgrep-native-v2-freeze-ubsfdzu8/zgrep \
  --cpu 4 --size-mib 4 --samples 7 --warmups 2 \
  --build-label 'Native frozen ReleaseFast' \
  --output /tmp/zgrep-native-resource-benchmark.json \
  > /tmp/zgrep-native-resource-benchmark.stdout
```

省略 before 保持 RG/zgrep 两组，启用 before 使用 RG/new/before 三组。公共参数固定单 worker，各组 child 都固定同一 CPU。执行顺序复用 `parallel_benchmark.sample_order`：两组按场景 offset 与 iteration 交替；三组在前六轮覆盖全部六种排列，再继续轮换。预热使用暖 page cache，没有 cache eviction。正式 runner 计入 child 启动、stdin 读取和 stdout capture。

stdin 使用 inherited pipe 和 64 KiB producer 写入，不增加 shell/Python child wrapper。producer 必须写完原始输入并关闭 pipe；退出、timeout 或错误时释放 read end 并 join 线程。每个 sample 保存 producer 的实际 written bytes、EOF、错误和线程状态。

`--size-mib` 支持显式的 1..64 MiB，`--samples` 最低为 5，`--timeout` 是每个 child 的有限正值。`--case` 可重复、按 OR 匹配，例如：

```sh
python3 tools/regex_resource_benchmark.py --self-test \
  --case tokens-sparse-long-4m-byte-word-count-matches
```

## 报告和完整性

每个 verification/warmup/sample 保存完整原始 count stdout、stderr（超过 64 KiB 时复用 gzip artifact）、RC、timeout、独立 oracle 和输入 hash。正式样本另存 seconds。报告保留全部执行顺序和所有 raw samples，负样本与失败都可直接审查。

每份输入的 file bytes 在开始和结束分别 SHA-256，同时核对不可变 stdin buffer 的结束 hash；不能只验证 seed。每组 binary、zgrep/regexz/icuz/ripgrep source manifest 也分别起止 hash。before 的 zgrep/regexz/icuz 独立保存为 `sources_start/sources_end` 中的 `before.*`，还提供 `before_binary_integrity_verified` 与 `before_source_integrity_verified`。新增工具与六份实际复用的工具文件另有 `tools_start/tools_end`，不修改已有 596 例工具的 manifest。

`binary_integrity_verified`、`source_integrity_verified`、`tool_integrity_verified`、`input_integrity_verified` 必须全部通过。Source/tool/input drift 返回 2，语义或资源失败返回 1；成功返回 0。`--build-label` 仅是调用者说明，不能替代 binary/source 身份或正确性证据。

Binary 完整性复用现有逐 executable 的起止 SHA 校验，再严格要求恰好为选中的两组或三组 identities；没有忽略或放宽 hash 错误。缺失组、额外组、before binary/source 漂移都会使性能报告无效。

## 独立 mocks

```sh
python3 tools/regex_resource_benchmark.py --mock-test \
  --output /tmp/zgrep-regex-benchmark-three-group-mocks.json
```

Mocks 使用合成 runner 返回值，不执行 subprocess 或真实计时；输入仍复用完整 4 MiB recipe/oracle。它们覆盖六种三组轮换、默认两组兼容、before 计数不一致时整轮不计时、测量中失败后中止与 raw 输出保留、before binary/source hash 漂移、缺失/额外 binary identities、独立 negative 列表，以及三组 self-test 无计时。

输入恢复与原始 gzip artifact 恢复沿用 [regex-resources.md](regex-resources.md) 的方法：从 `inputs` 中取 recipe，用同一版本 `generate` 重建，检查记录的 `sha256_start`。这份基准只支持报告中通过的固定场景、二进制与机器条件的结论。
