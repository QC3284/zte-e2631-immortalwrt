#!/bin/sh
# SPDX-License-Identifier: GPL-2.0+
#
# task-101 diag resume gate.
#
# The diag-0068 device session hung right after the MMU trap switched on:
# the resume path restored the whole register frame one slot low (r1..r11
# from word 0), so the code returning from the self-test fault ran with the
# wrong registers and the board never answered again.  The diag build only
# ships behind this gate:
#   1. the faulting store lives in its own function with its own stack frame
#      (push {r4, lr} ... pop {r4, pc}), so the landing pad needs no
#      register restoration at all;
#   2. the resume restores only sp, cpsr and pc, read from the exception
#      frame's S_SP/S_PSR/S_PC slots - never the register file;
#   3. the boot arm runs before the first initcall, publishes
#      IRQ_STACK_START_IN while the image is still writable, and refuses
#      when it cannot know the IRQ stack or when the D-cache is on;
#   4. the first page (vectors, IRQ_STACK_START_IN) and the control device
#      tree stay writable.
#
# The gate is source-anchored on purpose: the asm strings cannot be linked
# host-side, and a disassembly check needs a full cross build.  The workflow
# runs it on the patched tree right before the build.
#
# Usage: diag_resume_gate.sh <u-boot tree>

set -eu

U=${1:?usage: diag_resume_gate.sh <u-boot tree>}
here=$(cd "$(dirname "$0")" && pwd)
WF="$here/../../.github/workflows/uboot-build.yml"

DIAG="$U/board/zte/zxhn-e2631/e2631diag.c"
VEC="$U/arch/arm/lib/vectors.S"
BRD_R="$U/common/board_r.c"

# The diag patches are not part of the normal rescue series.
if [ ! -f "$DIAG" ]; then
	printf 'diag resume gate: SKIP (no e2631diag.c in the tree)\n'
	exit 0
fi

checks=0
fails=0
pass() { checks=$((checks + 1)); }
fail() { echo "FAIL: $*"; checks=$((checks + 1)); fails=$((fails + 1)); }
have() { grep -q -- "$2" "$1"; }
block() { sed -n "/$2/,/$3/p" "$1"; }

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# 1. the frame slot numbers come from the exception macros, not from the C file
slot() { sed -n "s/^#define $1[[:space:]]*\([0-9][0-9]*\).*/\1/p" "$VEC" | head -n1; }
s_sp=$(slot S_SP)
s_pc=$(slot S_PC)
s_psr=$(slot S_PSR)
if [ "$s_sp" = 52 ] && [ "$s_pc" = 60 ] && [ "$s_psr" = 64 ]; then
	pass
else
	fail "vectors.S frame slots changed (S_SP=$s_sp S_PC=$s_pc S_PSR=$s_psr)"
fi

# 2. the resume block: sp, cpsr and pc only
block "$DIAG" 'e2631_diag_resume:' '\.size[[:space:]]*e2631_diag_resume' > "$tmp/resume"
grep -q "ldr[[:space:]]*sp, \[ip, #$s_sp\]" "$tmp/resume" && pass || \
	fail "the resume does not load sp from the frame's S_SP slot (#$s_sp)"
grep -q "ldr[[:space:]]*r0, \[ip, #$s_psr\]" "$tmp/resume" && pass || \
	fail "the resume does not load the saved psr from slot #$s_psr"
grep -q 'msr[[:space:]]*cpsr_cxsf, r0' "$tmp/resume" && pass || \
	fail "the resume does not restore cpsr_cxsf from r0"
grep -q "ldr[[:space:]]*pc, \[ip, #$s_pc\]" "$tmp/resume" && pass || \
	fail "the resume does not branch through the frame's S_PC slot (#$s_pc)"
if grep -q 'ldm' "$tmp/resume"; then
	fail "the resume restores the register file (ldm) - frame layout risk"
else
	pass
fi
if grep -qE 'ldr[[:space:]]+(r12|lr), \[ip' "$tmp/resume"; then
	fail "the resume reloads r12/lr from the frame"
else
	pass
fi

# 3. the self-test store has its own frame and a landing pad right after it
block "$DIAG" 'e2631_trap_probe_store:' '\.size[[:space:]]*e2631_trap_probe_store' > "$tmp/store"
grep -q 'push[[:space:]]*{r4, lr}' "$tmp/store" && pass || \
	fail "the self-test store does not push {r4, lr}"
grep -q 'str[[:space:]]*r1, \[r0\]' "$tmp/store" && pass || \
	fail "the self-test store does not store through r0/r1"
grep -q 'pop[[:space:]]*{r4, pc}' "$tmp/store" && pass || \
	fail "the landing pad does not return with pop {r4, pc}"
store_line=$(grep -n 'str[[:space:]]*r1, \[r0\]' "$tmp/store" | head -n1 | cut -d: -f1)
pad_line=$(grep -n 'mov[[:space:]]*r0, #1' "$tmp/store" | head -n1 | cut -d: -f1)
if [ -n "$store_line" ] && [ -n "$pad_line" ] && [ "$pad_line" -eq $((store_line + 1)) ]; then
	pass
else
	fail "the landing pad is not the instruction right after the faulting store"
fi

# 4. the abort handler never rewrites the stack pointer
block "$DIAG" 'int e2631_diag_data_abort' '^}' > "$tmp/handler"
if grep -q 'ARM_sp' "$tmp/handler"; then
	fail "the data abort handler still assigns regs->ARM_sp"
else
	pass
fi
grep -q 'regs->ARM_pc += 4;' "$tmp/handler" && pass || \
	fail "the handler does not resume after the faulting store"

# 5. the boot arm runs before the first initcall and publishes the IRQ stack
have "$BRD_R" 'e2631_diag_trap_boot_arm();' && pass || \
	fail "board_init_r() does not call e2631_diag_trap_boot_arm()"
start=$(grep -n 'e2631_diag_phase("r-start");' "$BRD_R" | head -n1 | cut -d: -f1)
arm=$(grep -n 'e2631_diag_trap_boot_arm();' "$BRD_R" | head -n1 | cut -d: -f1)
if [ -n "$start" ] && [ -n "$arm" ] && [ "$arm" -gt "$start" ]; then
	pass
else
	fail "the boot arm does not follow the r-start checkpoint"
fi
block "$DIAG" 'int e2631_diag_trap_boot_arm' '^}' > "$tmp/bootarm"
grep -q 'IRQ_STACK_START_IN = gd->irq_sp + 8;' "$tmp/bootarm" && pass || \
	fail "the boot arm does not publish IRQ_STACK_START_IN"
grep -q 'if (!gd->irq_sp)' "$tmp/bootarm" && pass || \
	fail "the boot arm does not refuse without an IRQ stack"
have "$DIAG" '#include <asm/u-boot-arm.h>' && pass || \
	fail "e2631diag.c does not include asm/u-boot-arm.h for IRQ_STACK_START_IN"

# 6. arming safety: no D-cache, low vectors, first page and DTB writable
block "$DIAG" 'static int e2631_trap_arm_common' '^}' > "$tmp/arm"
grep -q 'sctlr & E2631_SCTLR_C' "$tmp/arm" && pass || \
	fail "the arm path does not refuse a live D-cache"
grep -q 'refused, D-cache is on' "$tmp/arm" && pass || \
	fail "the D-cache refusal is not reported"
grep -q 'E2631_SCTLR_V' "$tmp/arm" && pass || \
	fail "the arm path does not clear the high-vector bit"
grep -q 'e2631_trap_ro_start = e2631_trap_image + E2631_PAGE_SIZE;' "$tmp/arm" && pass || \
	fail "the first page is not excluded from the read-only window"
grep -q 'dtb = (u32)(uintptr_t)__dtb_dt_begin;' "$tmp/arm" && pass || \
	fail "the arm path does not take the relocated device tree from __dtb_dt_begin"
if grep -q '__dtb_dt_begin + (u32)gd->reloc_off' "$tmp/arm"; then
	fail "the device tree address adds the relocation offset twice"
else
	pass
fi
grep -q 'embedded device tree %08x is outside the image' "$tmp/arm" && pass || \
	fail "the arm path does not refuse when the embedded device tree is outside the image"
if grep -q 'gd->fdt_blob' "$tmp/arm"; then
	fail "the boot arm still uses gd->fdt_blob, which is the link address before initr_reloc_global_data"
else
	pass
fi
have "$U/board/zte/zxhn-e2631/e2631diag.h" 'extern u8 __dtb_dt_begin\[\];' && pass || \
	fail "the board header does not declare __dtb_dt_begin"
have "$DIAG" 'if (pa >= e2631_trap_ro_start && pa < e2631_trap_ro_end)' && pass || \
	fail "e2631_trap_fill_l2() does not honour both window ends"

# 7. the workflow runs this gate on the patched tree
have "$WF" 'Run the diag resume gate' && pass || \
	fail "uboot-build.yml has no diag resume gate step"
have "$WF" 'uboot-port/tests/diag_resume_gate.sh' && pass || \
	fail "uboot-build.yml does not call diag_resume_gate.sh"
have "$WF" 'diag resume gate: (PASS|SKIP)' && pass || \
	fail "uboot-build.yml does not assert the gate output"

# 8. the task-101 experiment gate (patch 0071)
DIAG_H="$U/include/e2631_diag.h"
BRD_F="$U/common/board_f.c"
RESCUE="$U/board/zte/zxhn-e2631/e2631rescue.c"

have "$DIAG_H" 'E2631_GATE_ADDR.*0x4ff00000u' && pass || \
	fail "the gate word is not at 0x4ff00000"
have "$DIAG_H" 'E2631_GATE_MAGIC.*0xe2636000u' && pass || \
	fail "the gate magic is not 0xe2636000"
n=0
for bit in RELOC_SHIFT POISON ETH_ARM ETH_READY ENV_SKIP FINE ETH_CONN; do
	have "$DIAG_H" "E2631_GATE_$bit" && n=$((n + 1))
done
[ "$n" -eq 7 ] && pass || fail "the gate does not define all seven bits"
have "$DIAG" 'e2631diag: gate: magic %08x mask %08x' && pass || \
	fail "the gate banner does not print the magic and the mask"
have "$DIAG" 'if (e2631_gate_valid)' && pass || \
	fail "the gate mask is not latched against the malloc pool clear"
block "$DIAG" 'void e2631_diag_gate_eth_quiesce' '^}' > "$tmp/quiesce"
grep -q 'ZX_DMA_CTRL_EN' "$tmp/quiesce" && pass || \
	fail "the quiesce path leaves the DMA engine enabled"
grep -q 'writel(0xffffffff, base + ZX_GLB_RESET);' "$tmp/quiesce" && pass || \
	fail "the quiesce path does not hold the GMAC block in reset"
# The boot arm runs from board_init_r() before initr_timer() and initr_dm(),
# so the arm-time path must not call a timer-based delay: get_ticks() panics
# with -ENODEV and do_reset() loops before the prompt (task-101, mask 0x4).
if grep -Eq 'mdelay|udelay|msleep|get_ticks' "$tmp/quiesce"; then
	fail "the GMAC quiesce calls a timer-based delay before initr_timer()"
else
	pass
fi
grep -q 'e2631_gate_reset_settle();' "$tmp/quiesce" && pass || \
	fail "the quiesce does not hold the reset pulse with the timer-free loop"
block "$DIAG" 'static void e2631_gate_reset_settle' '^}' > "$tmp/settle"
grep -q 'asm volatile("nop");' "$tmp/settle" && pass || \
	fail "the reset settle helper does not spin on nops"
have "$DIAG" 'poison refused, the image is not shifted' && pass || \
	fail "the poison does not refuse an unshifted image"
have "$DIAG" 'E2631_POISON_PATTERN.*0xa5c3e263u' && pass || \
	fail "the poison pattern is not the documented value"
have "$BRD_F" 'gd->relocaddr -= E2631_GATE_RELOC_SHIFT_SIZE;' && pass || \
	fail "board_init_f does not apply the relocation shift"
have "$BRD_R" 'e2631_diag_gate_banner();' && pass || \
	fail "board_init_r does not print the gate banner"
have "$BRD_R" 'e2631_diag_gate_eth_quiesce("at boot arm")' && pass || \
	fail "board_init_r does not quiesce the GMAC at the boot arm"
have "$BRD_R" 'e2631_diag_gate_poison_fill();' && pass || \
	fail "board_init_r does not lay the poison"
have "$BRD_R" 'environment read from flash skipped (env-skip)' && pass || \
	fail "the env-skip gate bit is not reported"
have "$BRD_R" 'INITCALL(initr_env_gate);' && pass || \
	fail "the environment initcall is not the gated wrapper"
n=0
for tag in reloc malloc console of_live; do
	have "$BRD_R" "INITCALL(e2631_diag_scan_$tag);" && n=$((n + 1))
done
[ "$n" -eq 4 ] && pass || fail "the fine scans are not wired into the initcalls"
have "$DIAG" 'sctlr %08x ttbr0 %08x relocaddr %08x' && pass || \
	fail "the checkpoints do not print SCTLR/TTBR0/relocaddr"
have "$DIAG" 'U_BOOT_CMD(e2631fix' && pass || \
	fail "there is no e2631fix command"
block "$RESCUE" 'int e2631_text_guard_repair' '^}' > "$tmp/repair"
grep -q 'e2631_diag_trap_off();' "$tmp/repair" && pass || \
	fail "the repair does not switch the read-only trap off first"
grep -q 'e2631_diag_trap_arm()' "$tmp/repair" && pass || \
	fail "the repair does not re-arm the trap"
have "$DIAG" 'U_BOOT_CMD(e2631poison' && pass || \
	fail "there is no e2631poison command"
have "$RESCUE" 'e2631_diag_gate_eth_quiesce("after boot-ready")' && pass || \
	fail "the boot-ready checkpoint does not quiesce the GMAC"
have "$RESCUE" 'e2631_diag_gate_eth_quiesce("after the new-conn scan")' && pass || \
	fail "the new-conn checkpoint does not quiesce the GMAC"

# 10. the 0074 experiment gates (no-net, wide poison, loop checkpoints)
CLI="$U/common/cli.c"
have "$DIAG_H" 'define E2631_GATE_NO_NET.*1u << 7' && pass || \
	fail "the no-net gate bit is not defined"
have "$DIAG_H" 'define E2631_GATE_POISON_WIDE.*1u << 8' && pass || \
	fail "the poison-wide gate bit is not defined"
have "$DIAG" 'E2631_POISON_WIDE_ADDR.*0x4ff89000u' && pass || \
	fail "the wide poison does not start at the old slot base"
have "$DIAG" 'E2631_POISON_WIDE_SIZE.*0x0005f000u' && pass || \
	fail "the wide poison does not span the whole slot"
have "$DIAG" 'E2631_GATE_POISON_WIDE)' && pass || \
	fail "the poison does not select the wide slot"
have "$DIAG" 'no-net %u' && pass || \
	fail "the banner does not report no-net"
have "$DIAG" 'poison-wide %u console-silent %u' && pass || \
	fail "the banner does not report poison-wide and console-silent"
have "$DIAG" 'gate bit 8 extends the slot to the whole old image' && pass || \
	fail "the e2631poison help does not document the wide slot"
have "$BRD_R" 'INITCALL(initr_net_gate);' && pass || \
	fail "the network initcall is not the gated wrapper"
have "$BRD_R" 'ethernet initcall skipped (no-net)' && pass || \
	fail "the gated network initcall does not report no-net"
have "$RESCUE" 'rescue network skipped (no-net)' && pass || \
	fail "rescue_loop does not honour no-net"
have "$BRD_R" 'e2631_diag_phase("main")' && pass || \
	fail "there is no main-loop checkpoint"
have "$CLI" 'e2631_diag_phase("cli")' && pass || \
	fail "there is no cli-entry checkpoint"
have "$CLI" 'include <e2631_diag.h>' && pass || \
	fail "cli.c does not include the checkpoint header"
have "$DIAG_H" 'void e2631_diag_gate_forget(void);' && pass || \
	fail "the gate latch forget is not declared"
have "$DIAG" 'void e2631_diag_gate_forget(void)' && pass || \
	fail "the gate latch forget is not implemented"
have "$BRD_F" 'e2631_diag_gate_forget();' && pass || \
	fail "board_init_f does not drop the latched mask"
if [ -n "$(grep -n 'e2631_diag_gate_forget();' "$BRD_F" 2>/dev/null)" ]; then
	forget=$(grep -n 'e2631_diag_gate_forget();' "$BRD_F" | head -n1 | cut -d: -f1)
	init=$(grep -n 'initcall_run_f();' "$BRD_F" | head -n1 | cut -d: -f1)
	[ "$forget" -lt "$init" ] && pass || fail "the latch is dropped after the initcalls"
else
	fail "the latch is dropped after the initcalls"
fi

# 11. the console-silent gate (bit 9)
CONSOLE="$U/common/console.c"
putc_body=$(awk '/^static void console_record_putc/{f=1} f{print; if (/^}$/) exit}' "$CONSOLE")
puts_body=$(awk '/^static void console_record_puts/{f=1} f{print; if (/^}$/) exit}' "$CONSOLE")
have "$DIAG_H" 'define E2631_GATE_CONSOLE_SILENT.*1u << 9' && pass || \
	fail "the console-silent gate bit is not defined"
have "$CONSOLE" 'include <e2631_diag.h>' && pass || \
	fail "console.c does not include the gate header"
printf '%s\n' "$putc_body" | grep -q 'E2631_GATE_CONSOLE_SILENT' && pass || \
	fail "console_record_putc does not honour the console-silent gate"
printf '%s\n' "$puts_body" | grep -q 'E2631_GATE_CONSOLE_SILENT' && pass || \
	fail "console_record_puts does not honour the console-silent gate"
gate_line=$(printf '%s\n' "$putc_body" | grep -n 'E2631_GATE_CONSOLE_SILENT' | head -n1 | cut -d: -f1 || true)
record_line=$(printf '%s\n' "$putc_body" | grep -n 'GD_FLG_RECORD' | head -n1 | cut -d: -f1 || true)
if [ -n "$gate_line" ] && [ -n "$record_line" ] && [ "$gate_line" -lt "$record_line" ]; then
	pass
else
	fail "console_record_putc writes the membuf before checking the gate"
fi

printf 'diag resume gate: %s (%d checks)\n' \
	"$([ "$fails" -eq 0 ] && echo PASS || echo FAIL)" "$checks"
[ "$fails" -eq 0 ]
