// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.shade;

import com.mojang.blaze3d.platform.InputConstants;
import net.minecraft.client.KeyMapping;
import net.minecraft.client.Minecraft;
import net.minecraft.client.Options;
import net.minecraft.network.chat.Component;

/** The same live option as the Lighting menu, toggled once per gameplay press. */
public final class PathGiKey extends KeyMapping {
	public PathGiKey() {
		// Vanilla uses this stable name as its fallback label on a Loader-only install.
		super("Toggle path-traced lighting", InputConstants.KEY_K, KeyMapping.Category.GAMEPLAY);
	}

	@Override
	protected boolean shouldSetOnIngameFocus() {
		return false;
	}

	@Override
	public void setDown(boolean down) {
		boolean pressed = down && !isDown();
		super.setDown(down);
		if (!pressed) return;
		Minecraft mc = Minecraft.getInstance();
		if (mc.player == null || mc.gui.screen() != null || mc.gui.overlay() != null) return;

		ShadeOption option = ShadeGiOptions.PATH_TRACING;
		int next = option.pos() == 0 ? 1 : 0;
		option.set(next);
		ShadeSettings.save(mc.gameDirectory.toPath());
		mc.player.sendOverlayMessage(Options.genericValueLabel(Component.literal(option.caption()), Component.literal(option.valueText(next))));
	}
}
