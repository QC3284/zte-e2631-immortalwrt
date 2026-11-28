/* SPDX-License-Identifier: GPL-2.0+ */
/*
 * Host fixture for the network start-up plan (task-100).
 *
 * The t92f cold-rescue session showed that the reference clock detector
 * must never decide whether the board pin mux is replayed: the pin mux is
 * board state, not clock state.  The same fixture pins the second half of
 * the plan: whenever this boot programmed the clock tree, the PHY has to
 * be reset so it re-negotiates against the new lane state instead of
 * keeping a link that was established by the previous owner.
 */

#include <stdio.h>

#include "e2631netstart.h"

static int failures;
static int checks;

static void check(const char *what, int ok)
{
	checks++;
	if (!ok) {
		printf("FAIL: %s\n", what);
		failures++;
	}
}

int main(void)
{
	struct e2631_netstart_plan cold;
	struct e2631_netstart_plan warm;
	int ready;

	cold = e2631_netstart_plan_make(false);
	warm = e2631_netstart_plan_make(true);

	/* Cold chain: nothing programmed the clock tree before us. */
	check("cold replays the pin mux", cold.run_pinmux);
	check("cold programs the refclock", cold.program_refclk);
	check("cold resets the PHY", cold.reset_phy);

	/* Warm residual with a matching clock state: board state only. */
	check("warm replays the pin mux", warm.run_pinmux);
	check("warm skips the refclock programming", !warm.program_refclk);
	check("warm skips the PHY reset", !warm.reset_phy);

	/* The pin mux is never part of the clock decision. */
	check("pin mux always runs", cold.run_pinmux && warm.run_pinmux);

	/* Programming the clock tree and resetting the PHY move together. */
	check("reset follows the programming",
	      cold.reset_phy == cold.program_refclk &&
	      warm.reset_phy == warm.program_refclk);

	/* The two plans differ only in the clock fields. */
	check("same board state, different clock state",
	      cold.run_pinmux == warm.run_pinmux &&
	      cold.program_refclk != warm.program_refclk);

	for (ready = 0; ready <= 1; ready++) {
		struct e2631_netstart_plan plan;

		plan = e2631_netstart_plan_make(ready != 0);

		check("pin mux invariant over ready", plan.run_pinmux);
		check("program is the inverse of ready",
		      plan.program_refclk == (ready == 0));
	}

	printf("network start fixture: %s (%d checks)\n",
	       failures ? "FAIL" : "PASS", checks);

	return failures ? 1 : 0;
}
