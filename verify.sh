#!/bin/sh
#==============================================================================
# verify.sh — full reproducible verification for the cross-platform rider
# pension-subsidy terminal.
#
#   sh verify.sh              # fixture replays + self-checking sims + synth
#   SKIP_SYNTH=1 sh verify.sh # simulation stages only (fast iteration)
#
# Requires: Icarus Verilog 11 (iverilog/vvp), Yosys 0.23, POSIX sh.
# All logs and artifacts land in build/.  The script exits non-zero if any
# stage reports a failure.
#==============================================================================
set -u
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
cd "$ROOT"
mkdir -p build/sim

FAIL=0
say() { printf '\n==== %s ====\n' "$*"; }

#------------------------------------------------------------------------------
# 0. Shipped neutral fixture replay for both synthetic batches (run.sh entry).
#------------------------------------------------------------------------------
for c in normal boundary; do
    say "fixture replay: samples/$c.hex (provided run.sh replay)"
    if sh run.sh replay "$c" > "build/sim/fixture-$c.log" 2>&1; then
        if grep -q 'input_records=' "build/sim/fixture-$c.log" && test -s build/input.vcd; then
            echo "PASS fixture-$c"; grep 'input_records=' "build/sim/fixture-$c.log" | sed 's/^/  /'
        else
            echo "FAIL fixture-$c: missing record summary or VCD"; FAIL=1
        fi
    else
        echo "FAIL fixture-$c (see build/sim/fixture-$c.log)"; FAIL=1
    fi
done

#------------------------------------------------------------------------------
# 1. Synthesis entry for the neutral input ROM (tool-chain sanity).
#------------------------------------------------------------------------------
say "synth-fixture (trace_rom only)"
if sh run.sh synth-fixture > build/sim/synth-fixture.stdout 2>&1 && test -s build/fixture.json; then
    echo "PASS synth-fixture -> build/fixture.json"
else
    echo "FAIL synth-fixture (see build/fixture-synth.log)"; FAIL=1
fi

#------------------------------------------------------------------------------
# 2. Main directed self-checking system test (113 assertions).
#------------------------------------------------------------------------------
say "compile + run tb_subsidy (conflict/partial/late-correction/48-stop/quota)"
if iverilog -g2012 -o build/sim/tb_subsidy.vvp \
        rtl/cdc_sync.v rtl/sync_fifo.v rtl/settle_engine.v rtl/subsidy_top.v \
        tb/tb_subsidy.v 2> build/sim/tb_subsidy.compile.log; then
    if vvp build/sim/tb_subsidy.vvp > build/sim/main.log 2>&1; then
        if grep -q '^TEST_PASS' build/sim/main.log; then
            echo "PASS tb_subsidy:"; grep -E '^TEST_PASS|^==== FINAL STATS' build/sim/main.log | sed 's/^/  /'
        else
            echo "FAIL tb_subsidy: no TEST_PASS (see build/sim/main.log)"; FAIL=1
            grep -E 'FAIL|WATCHDOG' build/sim/main.log | head -20 | sed 's/^/  /'
        fi
    else
        echo "FAIL tb_subsidy: vvp nonzero (see build/sim/main.log)"; FAIL=1
        tail -20 build/sim/main.log | sed 's/^/  /'
    fi
else
    echo "FAIL tb_subsidy compile (see build/sim/tb_subsidy.compile.log)"; FAIL=1
fi
test -s build/subsidy.vcd && echo "  VCD: build/subsidy.vcd"
test -s build/subsidy_summary.txt && sed 's/^/  /' build/subsidy_summary.txt

#------------------------------------------------------------------------------
# 3. Replay each shipped sample batch through the REAL product top.
#    The replay TB auto-detects the trace profile (the two shipped files are
#    labeled by batch name and encode the two scenarios described in docs).
#------------------------------------------------------------------------------
for c in normal boundary; do
    say "trace replay through subsidy_top: samples/$c.hex"
    if iverilog -g2012 -s tb_trace_replay -o "build/sim/replay-$c.vvp" \
            rtl/cdc_sync.v rtl/sync_fifo.v rtl/settle_engine.v rtl/subsidy_top.v \
            fixture/trace_rom.v tb/tb_trace_replay.v \
            -P "tb_trace_replay.FILE=\"samples/$c.hex\"" \
            -P "tb_trace_replay.DUMP=\"build/replay_$c.vcd\"" \
            2> "build/sim/replay-$c.compile.log"; then
        if vvp "build/sim/replay-$c.vvp" > "build/sim/replay-$c.log" 2>&1; then
            if grep -q '^REPLAY_PASS' "build/sim/replay-$c.log"; then
                echo "PASS replay-$c:"; grep -E '^REPLAY_RESULT|^REPLAY_PASS' "build/sim/replay-$c.log" | sed 's/^/  /'
            else
                echo "FAIL replay-$c: no REPLAY_PASS"; FAIL=1
                grep -E 'REPLAY FAIL|FAIL #' "build/sim/replay-$c.log" | head -20 | sed 's/^/  /'
            fi
        else
            echo "FAIL replay-$c: vvp nonzero"; FAIL=1; tail -20 "build/sim/replay-$c.log" | sed 's/^/  /'
        fi
    else
        echo "FAIL replay-$c compile (see build/sim/replay-$c.compile.log)"; FAIL=1
    fi
done

#------------------------------------------------------------------------------
# 4. Synthesize the SAME product top with the provided run.sh entry.
#    Yosys checks hierarchy, rejects inferred latches and writes JSON netlist.
#------------------------------------------------------------------------------
if [ "${SKIP_SYNTH:-0}" = "1" ]; then
    say "SKIP_SYNTH=1: product synthesis skipped"
else
    say "synthesize subsidy_top via run.sh synth (this takes a few minutes)"
    if sh run.sh synth subsidy_top \
            rtl/cdc_sync.v rtl/sync_fifo.v rtl/settle_engine.v rtl/subsidy_top.v \
            > build/sim/synth-run.stdout 2>&1; then
        if test -s build/netlist.json && grep -q 'End of script' build/synth.log; then
            echo "PASS synthesis subsidy_top -> build/netlist.json"
            grep -E 'select -assert-none|Found and reported 0 problems' build/synth.log | tail -3 | sed 's/^/  /'
            {
                echo "# subsidy_top synthesis resource summary (from build/synth.log)"
                grep -E '=== |Number of wire bits:|Number of cells:|\$_DFF' build/synth.log
            } > build/synth-stats.txt
            echo "  resource summary: build/synth-stats.txt"
            grep -A2 '=== subsidy_top ===' build/synth.log | sed 's/^/  /'
        else
            echo "FAIL synthesis: netlist/log incomplete"; FAIL=1
        fi
    else
        echo "FAIL synthesis (see build/synth.log)"; FAIL=1
        tail -30 build/synth.log | sed 's/^/  /'
    fi
fi

say "VERIFICATION SUMMARY"
if [ "$FAIL" -eq 0 ]; then
    echo "ALL STAGES PASSED"
    exit 0
else
    echo "ONE OR MORE STAGES FAILED"
    exit 1
fi
