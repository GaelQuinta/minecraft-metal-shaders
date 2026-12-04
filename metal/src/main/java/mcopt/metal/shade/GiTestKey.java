// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.shade;

import com.mojang.blaze3d.platform.InputConstants;
import net.minecraft.client.KeyMapping;
import net.minecraft.client.Minecraft;
import net.minecraft.network.chat.Component;

/**
 * Test bindings that A/B the GI_TRY_* switches in a world. ShadePixelGi reads the switches every frame, history kept. All are
 * unbound until assigned under Controls, so no key changes a switch by accident; the properties work without them.
 */
public final class GiTestKey extends KeyMapping {
	static final String LIGHT_MEMORY = "mcopt.shade.ptgi.try.lightMemory";
	// GI_TRY_FILTER: the temporal filter restarts history that a moved or removed light has left stale.
	static final String FILTER = "mcopt.shade.ptgi.try.filter";
	// GI_TRY_BOUNCE_REUSE: the first bounce is aimed partly at points that returned light before.
	static final String BOUNCE_REUSE = "mcopt.shade.ptgi.try.bounceReuse";
	private static final int LIGHTS = 0, MOVING = 1, BOUNCES = 2;
	private final int which;

	private GiTestKey(String name, int key, int which) {
		super(name, key, KeyMapping.Category.GAMEPLAY);
		this.which = which;
	}

	public static KeyMapping[] all() {
		return new KeyMapping[] {
			new GiTestKey("Toggle visibility-aware lights (test)", InputConstants.UNKNOWN.getValue(), LIGHTS),
			new GiTestKey("Toggle faster light changes (test)", InputConstants.UNKNOWN.getValue(), MOVING),
			new GiTestKey("Toggle remembered bounces (test)", InputConstants.UNKNOWN.getValue(), BOUNCES)};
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

		if (ShadeGiOptions.PATH_TRACING.pos() == 0) {
			mc.player.sendOverlayMessage(Component.literal(ShadeLang.t("Iluminación trazada desactivada: pruebas de GI sin cambios",
				"Path-traced lighting is off: GI tests unchanged")));
			return;
		}
		boolean lights = Live.b(LIGHT_MEMORY, false), moving = Live.b(FILTER, false), bounces = Live.b(BOUNCE_REUSE, false);
		if (which == LIGHTS) lights = !lights;
		else if (which == MOVING) moving = !moving;
		else if (which == BOUNCES) bounces = !bounces;
		set(LIGHT_MEMORY, lights);
		set(FILTER, moving);
		set(BOUNCE_REUSE, bounces);
		ShadeSettings.save(mc.gameDirectory.toPath());
		mc.player.sendOverlayMessage(Component.literal(state(ShadeLang.t("Luces visibles", "Visible lights"), lights) + " · "
			+ state(ShadeLang.t("Cambios de luz rápidos", "Faster light changes"), moving)
			+ " · " + state(ShadeLang.t("Rebotes recordados", "Remembered bounces"), bounces)));
	}

	private static String state(String name, boolean on) {
		return name + ": " + (on ? ShadeLang.t("Sí", "On") : ShadeLang.t("No", "Off"));
	}

	// Off removes the line from config/mcopt.properties, like any option back at its default.
	private static void set(String key, boolean on) {
		System.setProperty(key, Boolean.toString(on));
		ShadeSettings.changed(key, on ? "true" : null);
	}
}
