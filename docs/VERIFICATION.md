# 验证报告：来源冲突 × 部分到账 × 迟到更正并发场景

环境：Linux x86_64，Icarus Verilog 11.0 (`iverilog/vvp`)，Yosys 0.23，POSIX sh。
全部命令在仓库根目录 `/workspace` 执行；一键入口 `sh verify.sh`。

## 1. 验证层级

| 层级 | 入口 | 内容 | 结果 |
|---|---|---|---|
| 自带中性 trace 重放 | `sh run.sh replay normal/boundary` | 仓库 fixture ROM + trace TB，确认工具入口与样本可重放，产出 `build/input.vcd` | 两样本分别 6 / 8 条记录，退出 0 |
| 综合入口自检 | `sh run.sh synth-fixture` | 综合 `fixture/trace_rom.v`，无锁存器 | `build/fixture.json` 生成 |
| 定向系统测试 | `vvp build/sim/tb_subsidy.vvp`（由 `verify.sh` 编译） | 4 路独立平台时钟 + 独立回执时钟 + 核心时钟；113 项自检查断言；VCD + 文本摘要 | **TEST_PASS，checks=113 errors=0** |
| 样本产品级重放 | `tb/tb_trace_replay.v` × 2 | 直接读取 `samples/*.hex`（同一 `trace_rom`），增补完整元组后驱动真实 `subsidy_top` 全部 CDC 端口 | normal 轮廓 10 项、boundary 轮廓 17 项断言全过 |
| 产品综合 | `sh run.sh synth subsidy_top rtl/*.v` | Yosys `hierarchy -check`、`proc`、`select -assert-none t:$dlatch t:$adlatch`、`synth`、`check -assert`、JSON 网表 | 通过，0 problems，无锁存器 |

日志与波形：

- `build/sim/main.log` —— 定向测试全部 `[ok]` 行与 `TEST_PASS`
- `build/sim/replay-normal.log`、`build/sim/replay-boundary.log`
- `build/subsidy.vcd`、`build/replay_normal.vcd`、`build/replay_boundary.vcd`
- `build/subsidy_summary.txt` —— 检查数与存储/计数占用
- `build/synth.log`、`build/synth-stats.txt`、`build/netlist.json`

## 2. 要求的并发场景与断言对应

定向 TB 的 P2 阶段把下列事件在同一归集窗口内对齐：回执 R2（批次 100，+3000，
seq3）经 `rcv_clk` CDC 进入核心域并使 `port_pending[4]` 置位；平台更正 C1
（月份 12，来源 2）经 `pclk[1]` 进入并使 `port_pending[1]` 置位；随后在同一
`negedge clk` 同时拉起 `cls_valid`（关月 12）与 `q_valid`（骑手查询）；
主机结果读 `res_rd` 在此前已拉低并保持 **48 个 `posedge clk`**（`stop_window`
分支计数，检查 #32）。仲裁顺序由优先级决定为 R2 → C1 → 关窗 → 查询，
事件流实测顺序与检查 #35–#42 完全一致。

| 业务要求 | 关键观测（日志检查编号） | 期望 → 实测 |
|---|---|---|
| 冲突未决不计入 | P1 Q2（#7） | 两来源同月 → `STATUS=DISPUTE(3)`，归属合计 0 |
| 唯一归属 | P1 Q3（#9/#10） | 掩码 `0x01` 仅来源 1 置 `ATTR`；来源 2 置 `REJ`，20000 金额保留但不计归属；归属核准合计 10000 |
| 部分到账 | P1 Q4（#12） | R1 到账 6000/核准 10000，状态 `ATTR`，明细 `arrived=6000` |
| 关窗同拍回执归属 | P2 Qcoll（#23） | 冻结凭条 `apr=10000 arv=9000 ref=1000`——碰撞中的 R2（+3000）在关窗前被引擎提交，计入冻结值 |
| 退回只影响对应金额 | P1 #14、P2 #46、P3 #75/#76 | 批次 100 先退 1000（关窗前）、后退 2000（关窗后），`ref=3000`；P3 中 batch202 退 400 不影响 batch200 的 1000 与 batch201 的 500 |
| 迟到旧来源确认不挤掉归属 | P2 #28/#39/#47 | 被否决来源 2 的批次 101 回执 20000 记入明细留痕（`arrived[1]=20000`），但 `ATTR=0/REJ=1`，月归属合计仍 `apr=10000 arv=9000` |
| 迟到更正不改旧凭条 | P2 #44、replay M15 #10 | 关窗后注入 R3 退回、R4 旧来源回执、C2 更正；最终冻结凭条仍为 `apr=10000 arv=9000 ref=1000`；活台账变为 `arv=9000 ref=3000` |
| 更正索引交下次核验 | P2 #25/#48 | 每月唯一索引 `corr_vld=1, count=4, mask=0x03`（来源 {1,2}）；P3 经 `ACK_CORR` 清空、`ACK_SLIP`、`RELEASE` 后槽位释放（#52–#56） |
| 48 拍停读不丢结果 | P2 #32–#42 | 停读 48 拍期间并发 8 个事件；恢复排空恰好 8 条，顺序为 R2/PAY → C1/CORR → SLIP → R3/REFUND(postclose) → R4/PAY(postclose+rejected) → C2/CORR → DUP×2 |
| 重发不重复入账 | P2 #30/#31、P4 #106–#108 | 同一来件重发返回 `DUP`、同一回执 seq 重发返回 `DUP`；经另一独立平台时钟重发同样去重；`stat_dup=4`，金额不变 |
| 月份编号复用禁止 | P4 #94/#95 | 三槽占满后用另一令牌提交仍保留的月份 101 → `DEFER_SLOTS(2)`，槽位不变 |
| 额度受限先给原因 | P4 #96/#99/#106/#107 | 3 槽满时新月返回 `DEFER_SLOTS(2)` 且不分配；零金额返回 `ERR_AMOUNT(5)`；月内 4 明细后第 5 笔返回 `DEFER_DETAIL(3)`，明细数仍 4 |
| 未知回执批次 | P4 #111 | 返回 `ERR_BATCH(6)` |
| 决定/关窗幂等与前置条件 | P3 #78–#82 | 二次决定 `CMD_ERR_DECIDED`；二次关窗 `CMD_ERR_STATE`；未 ack 凭条时 release `CMD_ERR_NOTREADY` |
| 存储占用边界 | 全程统计 | 槽位 ≤3、每槽明细 ≤4、更正槽 ≤3、FIFO 深度 64；P2 停读窗口峰值 8、全流程峰值 19；`stat_ovf=0`；最终 `defer=5/dup=4` |
| 256 拍窗口节拍 | P4 #113 | tick 间隔监测 `tick_gap_bad=0` |

## 3. 两份仓库样本的产品级重放

当前仓库样本文件的实际场景内容（ pairs 在环境中曾被交换标签，TB 自动识别轮廓，
不依赖文件名）：

- `samples/normal.hex`（6 条）：月份 8，来源 1/2 先后报来，决定掩码 `0x03`
  （两来源均作为独立明细归属——一月可含多平台明细的聚合情形），批次 41 到账
  10000，关窗，查询。产品校验：两明细均 `ATTR`，冻结凭条 `apr=30000 arv=10000`，
  批次 42（20000）待确认，无更正索引，FIFO 5 事件，10 项断言全过。
- `samples/boundary.hex`（8 条）：月份 15，来源 1 批次 52 核准 10000，决定掩码
  `0x01`；批次 52 先到账 8000（关窗前），来源 2 更正，关窗，查询，批次 52
  退回 3000（关窗后），type7 主机停读 48 拍。产品校验：冻结凭条
  `apr=10000 arv=8000 ref=0` 不被后续退回改写；活台账 `ref=3000`；
  更正索引 `count=2 mask=0x03`；停读恢复后 6 个事件（含 slip/corr/refund）
  全部可见，17 项断言全过。

## 4. 综合结果（同一产品顶层 `subsidy_top`）

命令（与 README 给出的入口一致）：

```sh
sh run.sh synth subsidy_top \
  rtl/cdc_sync.v rtl/sync_fifo.v rtl/settle_engine.v rtl/subsidy_top.v
```

Yosys 0.23 通用门综合（未绑定厂商库；统计为结构规模，非 FPGA 布局后资源）：
`hierarchy -check -top subsidy_top` 层级正确（4× `cdc_req_rsp`@112bit、
1× `cdc_req_rsp`@57bit、1× `settle_engine`（内含 1× `sync_fifo`）、
1× `window_timer`、1× `reset_sync`）；`select -assert-none t:$dlatch t:$adlatch`
通过（无意外锁存器）；`check -assert` 报 0 problems；写出 `build/netlist.json`。

触发器规模（按层级实例计，详见 `build/synth-stats.txt`）：

| 组成 | 触发器 |
|---|---:|
| 事件 FIFO 64×128 | 8 211 |
| settle_engine（台账 3×616 bit、回执去重 16×32、查询包 648 bit 等） | 3 370 |
| 平台 CDC ×4（112 bit 收发载荷锁存与同步） | 964 |
| 回执 CDC ×1（57 bit） | 131 |
| window_timer + reset_sync | 19 |
| **合计** | **≈ 12 695 FF** |

综合耗时在本机约 2–3 分钟（Yosys 对宽打包记录做了较多 `proc_mux/opt_expr`），
`verify.sh` 默认会执行该步骤；迭代仿真用 `SKIP_SYNTH=1 sh verify.sh`。

## 5. 复现实验

```sh
sh verify.sh                 # 完整：fixture + 113 项定向 + 两样本重放 + 综合
SKIP_SYNTH=1 sh verify.sh    # 仅仿真
# 单独跑定向测试：
iverilog -g2012 -o /tmp/tb.vvp rtl/*.v tb/tb_subsidy.v && vvp /tmp/tb.vvp
```

期望末尾输出 `TEST_PASS tb_subsidy checks=113`、两条 `REPLAY_PASS`、
`ALL STAGES PASSED`，且 `build/subsidy_summary.txt` 为 `errors=0`。
