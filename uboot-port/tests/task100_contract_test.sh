#!/bin/sh
# SPDX-License-Identifier: GPL-2.0+
#
# task-100 source contract.
#
# The t92f cold-rescue session lost the lan1 data path right after the
# rescue printed its banner while the PHY reported 1 Gbps.  Two rules are
# enforced here because they cannot be exercised host-side:
#   1. the pin mux / GPIO replay is board state and always runs, no matter
#      what the reference clock detector reports;
#   2. when this boot programmed the clock tree, the PHY is reset before
#      autonegotiation so a link inherited from the previous owner cannot
#      survive the reprogramming.
#
# Usage: task100_contract_test.sh <u-boot tree>

set -eu

U=${1:?usage: task100_contract_test.sh <u-boot tree>}
here=$(cd "$(dirname "$0")" && pwd)
WF="$here/../../.github/workflows/uboot-build.yml"

NET="$U/board/zte/zxhn-e2631/e2631net.c"
NET_H="$U/board/zte/zxhn-e2631/e2631net.h"
START_H="$U/board/zte/zxhn-e2631/e2631netstart.h"
REF_H="$U/board/zte/zxhn-e2631/e2631refclk.h"
ETH_C="$U/drivers/net/zx279128s_eth.c"
ETH_H="$U/drivers/net/zx279128s_eth.h"

checks=0
fails=0

pass() { checks=$((checks + 1)); }
fail() { echo "FAIL: $*"; checks=$((checks + 1)); fails=$((fails + 1)); }

have() { grep -q -- "$2" "$1"; }

# line <file> <pattern>: first matching line number
line() { grep -n -- "$2" "$1" | head -n1 | cut -d: -f1; }

before() {
	a=$(line "$1" "$2")
	b=$(line "$1" "$3")
	[ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ]
}

# 1. the plan type lives in the shared header
have "$START_H" 'struct e2631_netstart_plan' && pass || fail "e2631netstart.h has no plan type"
have "$START_H" 'bool run_pinmux;' && pass || fail "plan has no run_pinmux member"
have "$START_H" 'bool program_refclk;' && pass || fail "plan has no program_refclk member"
have "$START_H" 'bool reset_phy;' && pass || fail "plan has no reset_phy member"

# 2. the pin mux is unconditional board state
have "$START_H" '\.run_pinmux = true,' && pass || fail "the plan does not force the pin mux"

# 3. the clock programming and the PHY reset move together
have "$START_H" '\.program_refclk = !refclk_ready,' && pass || 	fail "the plan does not follow the clock detector"
have "$START_H" '\.reset_phy = !refclk_ready,' && pass || 	fail "the PHY reset is not tied to the programming"

# 4. the refclock init consumes the plan, pin mux first, skip branch later
have "$NET" '#include "e2631netstart.h"' && pass || fail "e2631net.c does not include the plan header"
have "$NET" 'e2631_netstart_plan_make(' && pass || fail "e2631net.c does not build the plan"
have "$NET" 'if (plan.run_pinmux)' && pass || fail "e2631net.c does not gate the pin mux on the plan"
before "$NET" 'if (plan.run_pinmux)' 'network reference clock already set up' && pass || 	fail "the pin mux is not replayed before the skip branch"

# 5. only the programming path marks the clock tree as reprogrammed
have "$NET" 'refclk_programmed = true;' && pass || fail "the programming path does not record itself"
have "$NET" 'bool e2631_net_refclk_reprogrammed(void)' && pass || 	fail "e2631net.c has no accessor"

# 6. the accessor is visible to the network driver
have "$NET_H" 'e2631_net_refclk_reprogrammed' && pass || fail "e2631net.h does not declare the accessor"
have "$ETH_H" 'e2631_net_refclk_reprogrammed' && pass || 	fail "zx279128s_eth.h does not declare the accessor"

# 7. the driver resets the PHY before autonegotiation
have "$ETH_C" 'e2631_net_refclk_reprogrammed()' && pass || 	fail "the driver does not query the clock-programming state"
have "$ETH_C" 'phy_reset(phydev);' && pass || fail "the driver does not reset the PHY"
before "$ETH_C" 'phy_reset(phydev);' 'phy_startup(phydev)' && pass || 	fail "the PHY reset does not run before phy_startup()"
have "$ETH_C" 'PHY reset after the reference clock programming' && pass || 	fail "the driver does not print the PHY reset marker"

# 8. the detector header documents the split
have "$REF_H" 'pin mux' && pass || fail "e2631refclk.h does not document the board-state split"

# 9. the CI runs the fixtures and the gate
have "$WF" 'Compile and run the network start fixture' && pass || fail "the workflow has no netstart fixture step"
have "$WF" 'Run the task-100 source contract fixture' && pass || fail "the workflow has no task-100 contract step"
have "$WF" 'network start fixture: PASS' && pass || fail "the workflow does not assert the netstart fixture"
have "$WF" 'task-100 contract fixture: PASS' && pass || fail "the workflow does not assert the contract fixture"
have "$WF" 'task-100 gate:' && pass || fail "the workflow has no task-100 gate"

printf 'task-100 contract fixture: %s (%d checks)\n' 	"$([ $fails -eq 0 ] && echo PASS || echo FAIL)" "$checks"
[ "$fails" -eq 0 ]
