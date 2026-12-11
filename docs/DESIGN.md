# 跨平台流动骑手养老补贴终端 —— 归集与确认控制硬件工程

面向多平台按月缴费确认的可综合 Verilog 产品顶层 `subsidy_top`。本文档给出需求映射、
架构、时钟域 crossing、数据结构、关键语义、接口、存储占用与复现方法。验证证据见
[`VERIFICATION.md`](VERIFICATION.md)，一键复现见仓库根目录 `sh verify.sh`。

> 所有 RTL 均为可综合 Verilog-2001（Icarus `-g2005` 与 Yosys 0.23 均通过），
> 不依赖任何仿真专用构造；仿真平台在 `tb/`，与产品 RTL 分离。

## 1. 需求 → 工程映射

| 任务要求 | 工程实现 | 验证 |
|---|---|---|
| 多平台独立时钟提交 令牌/月份/来源/批次/核准金额 | 4 个独立 `pclk[i]` 的异步请求/响应 CDC 通道 `cdc_req_rsp`，载荷 112 bit；`PLAT_N` 可参数化扩展 | `tb_subsidy` P1/P3/P4 经 4 个不同周期时钟；`tb_trace_replay` 重放两批样本 |
| 到账回执在另一时钟域返回 | 独立 `rcv_clk` 的同一 CDC 通道（57 bit：来源/批次/金额/成功退回/序号） | 全部回执经 `rcv_clk` 驱动，周期 11 ns 与 `clk` 10 ns 不相关 |
| 同月份两平台先后报来；决定前两笔都不算最终到账 | 月份记录按 (token,month) 归集最多 4 个明细；未决定且来源数≥2 时查询状态为 `DISPUTE(3)`，归属金额合计为 0 | P1 Q2 断言 |
| 市级唯一归属决定；决定后旧来源迟到确认不能挤掉已定月份 | 决定携带 8 bit 获准来源位图，首决有效（重复决定回 `CMD_ERR_DECIDED`）；匹配明细置 `ATTR`，其余置 `REJ`；查询/凭条合计只计 `ATTR` | P1 Q3、P2 R4、P3 重复决定 |
| 骑手可查 等待/已归属/已到账/来源争议 | `q_resp` 打包状态字：`WAIT(0)/ATTR(1)/PAID(2)/DISPUTE(3)` + 冻结凭条 + 实时合计 + 4 明细 | 各阶段查询断言 |
| 月末凭条已用于核验，后到更正不得改写旧凭条，只指出受影响月份交下次核验 | 关窗时冻结 `slip_approved/arrived/refund/slip_id`；之后的更正/迟到回执/退回只更新活台账并写入每月唯一“更正/复核索引”（位图+计数+最新序号/金额），凭条字段永不变 | P2 #23/#44、replay M15 #10 |
| 一月结算最多 4 笔来件，资金方分别确认；退回只影响对应金额 | `MAXD=4` 明细；每明细独立 `approved/arrived/refund`；退回只累加本明细 `refund`；P3 四平台 + 三笔到账 + 一笔部分退回 | P3 全部明细断言 |
| 主机重发来件不得重复入账 | 来件按 (token,month,source,batch) 识别已有明细 → `RSP_DUP`，不新增；回执按 (source,batch,seq) 16 项日志去重 | P2 两次重发、P4 跨通道重发、回执重发 |
| 额度受限时收取下一笔金额前返回明确暂缓原因 | 3 个月份槽满 → `RSP_DEFER_SLOTS(2)`；月内 4 明细满 → `RSP_DEFER_DETAIL(3)`；零金额 → `RSP_ERR_AMOUNT(5)`；回执无匹配批次 → `RSP_ERR_BATCH(6)`；原因经 CDC 响应码原样返回平台，并写入结果事件流 | P4 配额/错误码检查（#96/#99/#106 等） |
| 归集时钟/来件/回执不同相位；关窗可能与回执、更正、查询同刻 | 所有外部事件先过 CDC 成为核心域粘性请求；单仲裁器每 3 拍服务一个事件，优先级 回执 > 平台0..3 > 决定 > 关窗 > 维护 > 查询；同刻待决时回执先于关窗提交 | P2 对齐碰撞 + 事件顺序断言 |
| 主机停读最多 48 结算拍，恢复后仍见旧月确认与待办更正 | 深度 64 的 FWFT 结果 FIFO + 持久 3 月台账/更正索引；TB 精确停读 48 拍并在并发突发后恢复排空，逐事件校验 | P2 #32–#48；replay M15 type7 |
| 月份 16 bit 循环编号，未结清凭条编号不得复用 | 仅 3 个保留月份槽；关窗→`slip_ack`→更正清空→`release` 才释放槽位；新月份在槽满、或该月份号仍被任意令牌的保留记录占用时被拒绝（跨令牌扫描） | P4 配额、释放流程与跨令牌复用检查（#94/#95） |
| 每 256 拍一个结算窗口 | `window_timer` 产生周期 256 的 `win_tick`；TB 监测相邻 tick 间隔恒为 256 | P4 #113 |
| 可反复接入不同平台批次 | 平台端口为统一参数化 CDC 事务通道，`PLAT_N` 可调；样本可替换/扩展；`tb_trace_replay` 直接吃 `samples/*.hex` | normal/boundary 两批均通过 |
| 实际综合同一产品顶层 | `sh run.sh synth subsidy_top rtl/*.v`（Yosys），无锁存器断言、`check -assert` 通过、产出 `build/netlist.json` | 见 VERIFICATION.md 资源表 |

## 2. 总体架构

```
        平台 A 时钟 pclk[0]      平台 B pclk[1]     平台 C pclk[2]   平台 D pclk[3]
   令牌/月/来源/批次/金额/序号      (独立周期 12/18/14/22 ns 于 TB)
        │ valid/ready/done/rsp        │                 │                │
   ┌────▼──────────┐ ┌────▼──────────┐ ┌────▼──────────┐ ┌────▼──────────┐
   │ cdc_req_rsp   │ │ cdc_req_rsp   │ │ cdc_req_rsp   │ │ cdc_req_rsp   │  异步请求/响应
   │ (toggle 握手) │ │               │ │               │ │               │  双向 toggle
   └────┬──────────┘ └────┬──────────┘ └────┬──────────┘ └────┬──────────┘
        └──────────┬──────┴─────────────────┴─────────────────┘
                   │ p_req[3:0] / p_data[4*112-1:0]  (clk 域粘性请求)
 资金方 rcv_clk(11ns) ──► ┌──────────────┐
 来源/批次/金额/退回/序号  │ cdc_req_rsp  │── r_req/r_data[56:0]
                          └──────┬───────┘
 市级受理决定 dec_* ──────────────┤
 窗口关闭 cls_* ──────────────────┤      ┌─────────────────────────────────────┐
 骑手查询 q_* ────────────────────┼─────►│          settle_engine              │
 主机维护 mnt_* ──────────────────┤      │  9 源固定优先级仲裁 + 3 拍服务 FSM  │
 主机结果读 res_rd ◄── FIFO ◄─────┘      │  ┌───────────────────────────────┐  │
        ▲                                │  │ slot_mem[0..2] 每槽 616 bit:  │  │
        │ res_data[127:0]/res_vld/count  │  │  头200b + 4×detail(104b)      │  │
        │ (FWFT, depth 64)               │  │  + 更正索引/冻结凭条/决定掩码   │  │
 办事人员主机（clk 域）                   │  │ rlog[16] 回执去重             │  │
                                         │  └───────────────────────────────┘  │
 周期 256 win_tick ◄── window_timer      │  query 打包 q_resp[647:0]           │
 rst_n ──► reset_sync（异步断言/同步释放）│  统计：槽/明细/更正/dup/defer/ovf    │
                                         └─────────────────────────────────────┘
```

文件：

| 文件 | 模块 | 作用 |
|---|---|---|
| `rtl/cdc_sync.v` | `sync2`, `reset_sync`, `cdc_req_rsp` | 两级同步、复位同步、异步请求/响应事务通道 |
| `rtl/sync_fifo.v` | `sync_fifo`, `window_timer` | 128×64 FWFT 结果 FIFO；256 拍窗口节拍 |
| `rtl/settle_engine.v` | `settle_engine` | 仲裁、月份台账、归属/关窗/更正/去重/配额、查询打包、事件 FIFO 写入、统计 |
| `rtl/subsidy_top.v` | `subsidy_top` | 产品顶层：4 平台 CDC + 1 回执 CDC + 复位/定时器/引擎互连与状态口 |
| `tb/tb_subsidy.v` | `tb_subsidy` | 113 项断言的定向系统测试（自检查 + VCD + 摘要） |
| `tb/tb_trace_replay.v` | `tb_trace_replay` | 直接重放 `samples/*.hex` 于真实产品（自动识别场景轮廓） |

## 3. 时钟域与 CDC 约定

- **核心域 `clk`**：归集时钟，引擎、台账、FIFO、主机查询/结果/维护接口全部在该域；
  复位经 `reset_sync` 异步断言、同步释放。
- **平台域 `pclk[3:0]`**：每个物理平台一个独立时钟位，顶层以打包向量暴露；
  通道源侧是标准 `valid/ready` 推送 + `done/rsp` 事务完成。TB 中四路周期分别为
  12/18/14/22 ns 且初始相位相同、长期漂移，足以验证“不保证同相位”。
- **回执域 `rcv_clk`**：资金确认独立时钟（TB 11 ns）。
- **CDC 机制**：请求侧用 toggle 翻转 + 目的域两级同步 + 边沿检测置粘性 `d_req`；
  载荷在源侧 launch 时锁入 `s_data_q` 并保持到响应返回，因此多 bit 数据由握手保证
  稳定，不依赖逐 bit 同步。引擎在 `S_DONE` 回 `d_ack` 与 4 bit 响应码，响应 toggle
  再同步回源域，产生单周期 `s_done` 并锁存 `s_rsp`。每端口单飞（single-flight），
  天然提供流控；平台/回执侧停顿任意拍都不丢事务。

## 4. 顶层主要接口（`subsidy_top`）

- 时钟复位：`clk, rst_n`；`pclk[3:0], p_rst_n[3:0]`；`rcv_clk, rcv_rst_n`。
- 平台事务（每通道）：`p_valid[i]` / `p_ready[i]` / `p_done[i]` /
  `p_data[4*112-1:0]`（切片 `i*112`）/ `p_rsp[4*4-1:0]`（切片 `i*4`）。
  112 bit 切片布局：`{kind[1:0]@111:110, token[31:0]@109:78, month[15:0]@77:62,
  source[7:0]@61:54, batch[15:0]@53:38, amount[23:0]@37:14, seq[7:0]@13:6}`；
  `kind=0` 来件，`kind=1` 更正。
- 回执事务：`rcv_valid/ready/done`、`rcv_data[56:0]` =
  `{seq[7:0]@56:49, refund@48, source[7:0]@47:40, batch[15:0]@39:24, amount[23:0]@23:0}`、
  `rcv_rsp[3:0]`。
- 核心域命令（valid/ready 握手 + `*_rsp_vld/*_rsp` 单拍结果）：
  决定 `dec_valid/dec_month/dec_mask`；关窗 `cls_valid/cls_month`；
  查询 `q_valid/q_token/q_month` → `q_rsp_vld/q_resp[647:0]`；
  维护 `mnt_valid/mnt_month/mnt_op[1:0]`（1=ack 凭条，2=ack 更正索引，3=释放槽位）。
- 主机结果流：`res_rd`（FWFT 弹出）、`res_data[127:0]`、`res_vld`、
  `res_count[6:0]`、`res_full`。
- 状态/占用：`stat_slots_used[2:0]`、`stat_details[5:0]`、`stat_corr_slots[2:0]`、
  `stat_dup[15:0]`、`stat_defer[15:0]`、`stat_ovf`、`port_pending[4:0]`、`win_tick`。

响应码：`0 OK / 1 DUP / 2 DEFER_SLOTS / 3 DEFER_DETAIL / 5 ERR_AMOUNT /
6 ERR_BATCH / 8 CMD_ERR_NOMONTH / 9 CMD_ERR_MASK / 10 CMD_ERR_DECIDED /
11 CMD_ERR_STATE / 12 CMD_ERR_NOTREADY / 13 CMD_ERR_OP`。

128 bit 事件字：`kind[127:124]`、`flags[123:120]`（bit1=关窗后、bit2=被否决来源、
bit3=重复）、`month[119:104]`、`token[103:72]`、`source[71:64]`、`batch/slip_id[63:48]`、
`amount[47:24]`、`code/seq/mask[23:16]`、`cycle[15:0]`。

## 5. 存储结构与占用（综合后）

- 月份台账 `slot_mem[0..2]`，每槽 **616 bit**：200 bit 头
  （valid/decided/closed/slip_acked/corr_valid、更正位图 8、计数 4、最新序号 8、
  最新更正金额 24、month 16、token 32、明细数 3、slip_id 16、冻结凭条
  approved/arrived/refund 各 24、决定掩码 8）+ 4 × 104 bit 明细
  （valid/attr/rej + source 8 + batch 16 + approved/arrived/refund 各 24）。
- 回执去重日志 `rlog_key[0..15]`（32 bit `{source,batch,seq}` + 16 bit valid 位图 +
  轮转指针）。
- 主机事件 FIFO `sync_fifo`：**64 × 128 bit** FWFT。
- 查询响应寄存器 `q_resp[647:0]`。

Yosys 0.23 通用门综合（无厂商库，仅结构统计，详见 `build/synth-stats.txt`）：

| 结构 | 触发器数（按实例计） |
|---|---:|
| 事件 FIFO 存储 64×128（`$_DFFE_PP_` 8192 + 控制 19） | 8 211 |
| `settle_engine`（含 3×616 台账、16×32 去重表、648 位查询包等） | 3 370 |
| 4 × 平台 CDC（DATA_W=112，每通道收发两份载荷锁存） | 4 × 241 = 964 |
| 1 × 回执 CDC（DATA_W=57） | 131 |
| `window_timer` / `reset_sync` | 17 / 2 |
| **合计触发器** | **≈ 12 695** |

`run.sh synth` 中的 `select -assert-none t:$dlatch t:$adlatch` 通过，
`check -assert` 报告 0 problems；JSON 网表 `build/netlist.json`。

## 6. 关键语义（硬件化的业务规则）

1. **归集与争议**：来件按 `(token,month)` 找槽；不存在则在 3 个空槽中分配，
   槽满返回 `DEFER_SLOTS` 且不写任何状态。同月不同 source 的明细并存（最多 4）。
   未决定时 `calc_status` 统计不同 source 数：≥2 → `DISPUTE`，否则 `WAIT`。
2. **唯一归属**：决定按月份定位保留槽（保留期内月份号唯一）；掩码非零且月份尚未决定
   才生效；按 `mask[source-1]`（source 1..8；越界映射到最高位）给每条明细打
   `ATTR/REJ`。首决不可更改。决定后新到明细按当前掩码即时分类。
3. **关窗与同拍竞态**：关窗计算所有 `ATTR` 明细的 approved/arrived/refund 之和并
   冻结进凭条，分配单调 `slip_id`，推送 `EV_SLIP`。仲裁优先级保证同一仲裁窗口内
   已同步待决的回执先于关窗被服务——即“关闭前已经握手的回执属于该月”；
   关窗之后才被引擎服务的回执/退回一律走“关窗后变更”路径。
4. **旧来源迟到确认**：对 `REJ` 明细或已关窗槽位的回执，金额仍记入该明细（留痕），
   但不进入任何 `ATTR` 合计、不改冻结凭条；同时在每月唯一更正/复核索引中置
   `corr_valid`、OR 来源位图、计数饱和加一、更新最新序号/金额，并产生
   `EV_PAY`（flags=`POSTCLOSE|REJECTED`）等事件交主机下一次核验。
5. **更正不改凭条**：`kind=CORR` 事务只写更正索引，不触碰明细金额与 slip 字段。
   主机 `ACK_CORR` 清空索引；`ACK_SLIP` 标记凭条已用于核验；`RELEASE` 仅在
   `closed && slip_acked && !corr_valid` 时清槽，返回 `OK` 或 `NOTREADY`。
   这把“旧凭条已被办事人员使用、后到更正交下一次核验”固化为存储释放条件。
6. **部分到账与退回隔离**：到账/退回金额做 24 bit 饱和累加，只更新匹配的
   `(source,batch)` 明细；P3 验证 batch202 退回 400 时 batch200 的 1000 与
   batch201 的 500 不受影响。
7. **幂等**：来件重发命中既有 `(token,month,source,batch)` → `DUP`，不增明细、
   不改金额；回执重发命中 `(source,batch,seq)` 日志 → `DUP`，不重复入账。
8. **48 拍停读**：主机不弹 FIFO 时事件在 64 深队列中累积（协议速率下峰值远低），
   且月份台账/索引可随时经查询端口重读；TB 实测停读 48 拍并发突发后恢复，
   8 个事件按序完整排空，旧月凭条/确认/更正状态全部可查。
9. **窗口节拍**：`window_timer` 每 256 个 `clk` 脉冲一个 `win_tick`；
   关窗动作仍由 `cls_*` 命令携带月份触发（与协议事件类型 4 对应），定时器提供节拍基准。

## 7. 样本与字段增补说明

`samples/*.hex` 每个 64 bit 字只编码 `{delay[63:56], type[47:40], A[39:24],
B[23:8]}`（见 `protocol.md`），不含 32 位令牌与 24 位金额、也不含来件批次
（批次只在类型 3 回执的 A 中出现）。因此 `tb/tb_trace_replay.v` 作为**参考驱动**，
按记录序号把完整元组增补到产品端口（固定终端令牌 `32'h51D0_0001`，批次与金额按
样本故事表分配），时序/顺序/延迟严格沿用 ROM 解码。该 TB 会从事件流自动识别场景
轮廓（是否含 type 7），所以样本文件改名/交换标签也能正确校验。仓库当前两份样本的
实际内容为：`normal.hex`＝月份 8 的双来源/掩码 3/部分聚合（6 条），
`boundary.hex`＝月份 15 的单来源/决定掩码 1/到账+退回/更正/关窗/查询/停读 48
（8 条）；`verify.sh` 对两份都跑通。

## 8. 复现实验

```sh
sh verify.sh                 # 全部：fixture 重放 + 113 项定向测试 + 两样本产品重放 + 综合
SKIP_SYNTH=1 sh verify.sh    # 仅仿真阶段（约十几秒）
sh run.sh synth subsidy_top \
  rtl/cdc_sync.v rtl/sync_fifo.v rtl/settle_engine.v rtl/subsidy_top.v   # 官方综合入口
sh run.sh replay normal      # 仓库自带中性 trace 重放（产出 build/input.vcd）
```

关键产物：`build/sim/main.log`（113 断言）、`build/sim/replay-{normal,boundary}.log`、
`build/subsidy.vcd`、`build/replay_*.vcd`、`build/subsidy_summary.txt`、
`build/synth.log`、`build/synth-stats.txt`、`build/netlist.json`。
