# 跨平台养老补贴的缴费归集与分期确认

用于新型就业形态服务权益终端的数字硬件工程。

`protocol.md` 说明接口信息和合成来件。`samples` 中的输入为本地合成事件，可替换为其他号码、时序及有效范围。环境需 Icarus Verilog 11.0、Yosys 0.23 和 POSIX shell。

运行 `sh run.sh replay normal` 或 `sh run.sh replay boundary` 可重放来件并查看 `build/input.vcd`。`sh run.sh synth-fixture` 仅综合非产品输入 ROM，以检查工具入口。

产品 RTL 完成后可用 `sh run.sh synth <顶层模块名> <Verilog 源文件列表>` 检查层级、意外锁存器和综合网表。此入口不会替代产品功能验证。
