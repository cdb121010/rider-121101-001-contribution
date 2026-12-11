# 跨平台养老补贴的缴费归集与分期确认

用于新型就业形态服务权益终端的数字硬件工程。

`protocol.md` 说明接口信息和合成来件。`samples` 中的输入为本地合成事件，可替换为其他号码、时序及有效范围。环境需 Icarus Verilog 11.0、Yosys 0.23 和 POSIX shell。

运行 `sh run.sh replay normal` 或 `sh run.sh replay boundary` 可重放来件并查看 `build/input.vcd`。`sh run.sh synth-fixture` 仅综合非产品输入 ROM，以检查工具入口。

产品 RTL 完成后可用 `sh run.sh synth <顶层模块名> <Verilog 源文件列表>` 检查层级、意外锁存器和综合网表。此入口不会替代产品功能验证。

## 产品 RTL 与验证（跨平台养老补贴归集与确认控制）

已交付可综合产品顶层 `subsidy_top`（`rtl/`）：4 路独立平台时钟 CDC 来件端口、
独立资金回执时钟 CDC、市级归属决定/月末关窗命令、骑手查询状态字、主机结果 FIFO
与维护/槽位释放接口，内置 3 个保留月份槽 × 每月 4 明细、每月一份更正索引、
来件/回执幂等去重与明确的暂缓原因码。设计说明见 [`docs/DESIGN.md`](docs/DESIGN.md)，
验证矩阵与综合资源见 [`docs/VERIFICATION.md`](docs/VERIFICATION.md)。

```sh
sh verify.sh                 # 一键：fixture 重放 + 113 项定向自检 + 两样本产品重放 + 综合
SKIP_SYNTH=1 sh verify.sh    # 只跑仿真（快速迭代）
sh run.sh synth subsidy_top \
  rtl/cdc_sync.v rtl/sync_fifo.v rtl/settle_engine.v rtl/subsidy_top.v
```

定向测试覆盖来源冲突→唯一归属、部分到账与退回隔离、关窗/回执/更正/查询同刻竞态、
旧来源迟到确认不挤掉已定月份、迟到更正只入索引不改旧凭条、主机停读 48 拍恢复、
重发去重、槽位/明细配额暂缓与存储占用；`tb/tb_trace_replay.v` 还把
`samples/normal.hex` 与 `samples/boundary.hex` 原样重放进真实顶层。
最近一次结果：`TEST_PASS tb_subsidy checks=113 errors=0`、两条 `REPLAY_PASS`、
Yosys 综合无锁存器且 `check -assert` 通过（产物在 `build/`）。
