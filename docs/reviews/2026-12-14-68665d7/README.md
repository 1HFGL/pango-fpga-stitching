# MES50HP 植被监测版审查记录

[阅读审查报告](审查报告.md) · [下载复现包](MES50HP_review_68665d7.zip?raw=true) · [查看被审查的提交](https://github.com/1HFGL/pango-fpga-stitching/commit/68665d7df9b9efb84ce5b6c12c41890b403b188b)

这次审查针对 2026 年 12 月 14 日的 `68665d7`，对应发布位流 `1F85681E`。本目录保留当时的报告和测试记录。复现用例展示了已观察到的行为，修复和实板验收仍待完成。

| 复核项 | 记录 |
|---|---|
| 切换标定预设、单眼转全景、KEY6 确认窗口 | [完整画幅仿真](ModelSim_full.log) |
| 两个仿真器对照 | [ModelSim](ModelSim_short.log) · [Icarus Verilog](Icarus_short.log) |
| 采样间隔和周期 | [计时仿真](ModelSim_timer.log) |
| 官方测试和自标定回归 | [测试摘要](official-tests.log) · [37 组用例](calib_37.csv) |
| 发布位流与本机重建 | [发布数据](github_pds.json) · [本机重建数据](cold_pds.json) · [位流字节对比](bitstream_compare.txt) |

## 复现

在本目录下运行以下命令。Python 需要 3.11 或更新版本。第一条命令只在临时副本中检查换行差异，后两条按本机可用仿真器任选其一。若单独下载复现包，请将命令中的 `../../..` 换成被审查版本的工程根目录。

```powershell
python replay.py ../../.. --mode check
python replay.py ../../.. --mode modelsim --full
python replay.py ../../.. --mode iverilog
```

[校验清单](SHA256SUMS.txt)覆盖原报告、两个测试台、重放脚本和验证记录。压缩包包含上述文件和清单，SHA-256 为 `d738a56a40afa0a347205021c5552c31116aa76e2342175786cd99944ad9c806`。
