/*
 * Copyright 2026 mcbench contributors
 * SPDX-License-Identifier: Apache-2.0
 */
package mcbench;

/**
 * While mcbench runs the OS cursor stays free (mixin.MouseFreeMixin, mixin.MouseHandlerMixin): a run no longer locks the
 * user's pointer into the game's display. {@code -Dmcbench.grabMouse=true} brings vanilla's grab back.
 */
public final class MouseFree {
	private MouseFree() {
	}

	public static boolean on() {
		return !Boolean.getBoolean("mcbench.grabMouse");
	}
}
