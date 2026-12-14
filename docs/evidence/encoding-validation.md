# 显式编码、批量转码与工作区验证（2026-12-15）

本轮实现完整 WHATWG 显式编码，并按实测修复标量转换和跨文件大缓冲分配开销。完整库目标仍在进行中。

## 功能与实现

- 完整228条WHATWG映射，接受222标签/39canonical编码；replacement拒绝、ASCII/Latin1→Windows-1252。注册表保留来源与许可，不使用ICU宽松别名。
- 映射与标量状态复用icuz；局部适配UTF8错误消费、Big5双码点、GBK四字节、ShiftJIS非法扩展、ISO2022JP转义。没有新增CJK映射表。
- auto保留自动UTF8原始字节，explicit UTF8替换非法序列；none不解码，--no-encoding恢复auto。UTF8BOM不覆盖explicit legacy、UTF16BOM可覆盖；2B source BOM剥离独立于3B decoder识别。
- Reader模拟3B peeker与8KiB raw decoder批次，decoded输出长度可变，binary先于本fill匹配；searchDecodedSlice避免已解码数据再次转码。偏移为decoded UTF8字节。
- ASCII批量路径使用标准SIMD检查，UTF16用deinterlace缩窄；非ASCII、pending、BOM和stateful错误继续走同一适配。OOM回滚与结果所有权转移保持。
- SearchWorkspace显式保留输入缓冲，CLI在文件之间复用；编码/匹配/context状态仍每次初始化。工作区单worker使用并由deinit释放完整backing allocation。

## 最终门禁

- Debug / ReleaseFast 单元 **118/118**；`zig build test install -Doptimize=ReleaseFast -j1 --summary all`成功。
- 对rg16完整差分 **1634/1634**：1434 deterministic +200 random，其中1023 encoding分类，包括以前611基础案例。
- 独立seeded非法字节 **900/900**，含UTF/CJK/stateful截断与错误消费。
- 全41输入格式1MiB内存/早停 **205/205**，RSS峰值 **21.82MiB**；12代表解码路径各256MiB **60/60**，峰值 **21.57MiB**。全部低于64MiB门禁，无timeout，slow infinite q/m1 EOF前退出。
- 编码、缓冲、长行/上下文、分配失败与跨文件状态有库级测试；multiline仍读取完整输入并受max_bytes约束。
- 所有最终差分、内存和两套性能报告使用同一binary **15eeb2201d1b1bd7c9df315f52cb285ca9ba15df1d728e81cf7e1ede69dec36e**，reference **b34d842ed953e640337d17e5ab29530713d76cdc446172f311617e47beea720d**，起止hash一致。
- Reference为本地源码构建的ripgrep16.0.0 rev3e85c6c148，完整HEAD3e85c6c148fdce38a99ceeb9d2780dc7b03b4a4f。

## 默认性能

CPU4、暖缓存、32MiB大文件/512×8KiB小文件，每工具每场景7次交替，逐次验证相同count stdout/exit。包含启动、遍历、I/O与捕获输出。

| 场景 | rg中位数ms | zgrep中位数ms | rg / zgrep |
| --- | ---: | ---: | ---: |
| ascii-rare | 4.962 | 4.427 | 1.121× |
| ascii-dense | 16.475 | 11.898 | 1.385× |
| ascii-absent | 4.908 | 4.479 | 1.096× |
| regex-dense | 36.015 | 24.250 | 1.485× |
| many-small-files | 4.878 | 4.030 | 1.210× |

默认五个中位数均领先；这些数据只适用于所测场景，不证明真实语料、cold cache、并行或库级API的性能。

## 显式编码性能

CPU4、暖缓存、各约8MiB deterministic encoded file，每工具每编码7次交替，逐次验证count和exit。

| 编码 | rg中位数ms | zgrep中位数ms | rg / zgrep |
| --- | ---: | ---: | ---: |
| utf-8 | 6.693 | 7.119 | 0.940× |
| windows-1252 | 7.248 | 6.475 | 1.119× |
| utf-16le | 6.272 | 8.054 | 0.779× |
| gb18030 | 8.043 | 8.197 | 0.981× |
| big5 | 7.749 | 6.511 | 1.190× |
| shift_jis | 7.367 | 6.147 | 1.198× |
| iso-2022-jp | 12.360 | 6.309 | 1.959× |

四个显式编码领先，UTF8/UTF16LE/GB18030仍落后，因此完整性能目标尚未达到。UTF16LE约慢28%，UTF8约慢6%，GB18030差距约2%需进一步稳定验证。

## 负结果与优化依据

首轮标量版本已保存：UTF8约110ms、Windows1252约129ms、UTF16LE约18ms，远慢于同次reference。优化后的对应中位数约7.12/6.48/8.05ms；两组语料hash一致，但测量时间段不同，应结合各组同次reference与raw samples判断，不把全部差异单归因。

strace小文件调查（非timing benchmark）显示zgrep由588次mmap/munmap分别降为77次，去掉511对重复大缓冲分配；两次query结果与reference一致。Syscall记录和原始标量性能都保留，未用只挑选正结果的方式建立结论。

## 证据与剩余目标

最终报告为[encoding-differential.json](encoding-differential.json)、[encoding-malformed.json](encoding-malformed.json)、[encoding-memory-all.json](encoding-memory-all.json)、[encoding-memory-large.json](encoding-memory-large.json)、[encoding-default-benchmark.json](encoding-default-benchmark.json)、[encoding-explicit-benchmark.json](encoding-explicit-benchmark.json)。initial/scalar报告保留早期结果。

更多Rust regex语义、JSON/替换、并行库API、真实语料与Rust库级基准仍待完成；当前完整目标仍为[../roadmap.md](../roadmap.md)。独立[printer-reference.md](../printer-reference.md)记录下阶段审计，未把未实现功能当作完成。
