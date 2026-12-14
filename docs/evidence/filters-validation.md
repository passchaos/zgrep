# Git、类型与路径过滤验证（2026-12-14）

本轮实现核心目录过滤；完整库目标仍在进行中。

## 实现

- Ignore按custom(.rgignore)、.ignore、.gitignore、Git info/exclude、global、explicit顺序决策；同来源按更深scope、后文件/后行优先，返回none/ignore/whitelist。
- 保留祖先规则，按最近Git根截断旧Git-local规则；支持gitfile和commondir工作树exclude、HOME/XDG/global/system excludesFile查找。配置提取复用regexz，依照reference的有限语法，不展开Git include链或repo-local core.excludesFile。
- partial解析保留有效规则，报告坏glob行；walker静默丢弃坏UTF8行。规则文件警告与目录I/O错误分别记录，missing --ignore-file不改变成功匹配的退出码。
- ignore-case作用于automatic/global；explicit ignore文件保持敏感。白名单可以越过隐藏过滤，类型拒绝仍优先于ignore白名单；CLI glob override优先于ignore与types。
- 导入当前reference的完整231类型/647globs，支持顺序-t/-T、all snapshot、add/include/clear、延迟校验与完整type-list。类型名复用icuz Unicode属性。
- glob增加嵌套/跨组件brace、POSIX ASCII类、Unicode范围的byte语义与ASCII-i；严格CLI和宽松Gitignore选项分开。fsz glob已审计，其错误/递归语义不同，未作为直接依赖替代当前接口。
- 保留显式根argv顺序，目录按同级entry排序后DFS，避免lib.py与lib/code.py的wholepath排序差异。

## 验证与版本

- Debug / ReleaseFast 单测均 **96/96**；包含来源优先级、Git boundary、true nonrepo、hidden/type决策、partial/ancestor/entryname分配失败清理。
- `zig build test install -Doptimize=ReleaseFast -j1 --summary all` 成功。
- 完整差分 **611/611**：411 deterministic + 200 random，其中112新增filter分类；stdout bytes与exit精确比较。
- Reference在~/Work/ripgrep当前HEAD用`cargo build --release --locked -j 1`构建，为**ripgrep16.0.0 rev3e85c6c148**，完整源码HEAD为`3e85c6c148fdce38a99ceeb9d2780dc7b03b4a4f`。
- zgrep SHA-256：`9805e31684fd6e6f455c3560f3232610eae9b22d05eb9507d1f00dd4c4303f0b`。
- Reference SHA-256：`b34d842ed953e640337d17e5ab29530713d76cdc446172f311617e47beea720d`。
- 差分与性能报告起止hash一致，使用同一zgrep/reference binary。所有差分进程隔离HOME/XDG/Git配置，按case注入配置与cwd，避免用户配置污染。
- type-list完整输出SHA-256为`3572841b91c4ae3e95f35a4673952f4bb6b897c02e66eeb3796cc0cdb00e1602`。

[filters-differential.json](filters-differential.json)保存最终结果；[filters-differential-initial.json](filters-differential-initial.json)保留599/609初轮差异，随后修复9项顺序、1项explicit大小写并新增2项global回归。

## 性能影响

固定CPU4、暖缓存、32MiB大文件和512×8KiB小文件，各程序各场景7次交替测量。每次校验同样的count stdout与exit，包含进程启动、遍历、I/O和输出捕获。

| 场景 | rg16中位数ms | zgrep中位数ms | rg / zgrep |
| --- | ---: | ---: | ---: |
| ascii-rare | 4.814 | 4.448 | 1.082× |
| ascii-dense | 15.605 | 11.454 | 1.362× |
| ascii-absent | 4.907 | 4.453 | 1.102× |
| regex-dense | 32.374 | 21.687 | 1.493× |
| many-small-files | 4.019 | 4.538 | 0.886× |

四个场景领先，多小文件约慢13%，完整性能目标尚未达到。主机负载约3.12（32逻辑CPU），原始样本和范围在[filters-benchmark.json](filters-benchmark.json)。此前15版报告保持历史版本；这些测量不应直接归因于单一代码变更，亦不能支持真实语料、库级API、并行场景和其它硬件的结论。

## 剩余完整目标

显式编码、更多Rust regex语义、通用JSON/替换输出、并行库API与Rust库级性能基准仍待完成。文件过滤的复杂平台/权限/更多VCS边界还需扩展验证；glob brace限额与已覆盖语法见[../ignore.md](../ignore.md)。完整目标保持[../roadmap.md](../roadmap.md)中的范围。
