// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.shade;

import com.mojang.blaze3d.platform.InputConstants;
import net.minecraft.client.KeyMapping;
import net.minecraft.client.Minecraft;
import net.minecraft.network.chat.Component;

/**
 * A/B bindings for the light cache, smoother bounces and the speck filter, so a tester can compare each in a world.
 * Registered, like GiTestKey's developer aids, only with -Dmcopt.shade.ptgi.dev=true (PathGiKeyOptionsMixin; "A/B" is a
 * tester's word), unbound until assigned under Controls. Their names are the bindings' saved identifiers and keep the
 * features' earlier names. Each writes the same properties as the GI page's row,
 * says the state in effect on the action bar, and keeps the lighting history; GiWarmUp builds both states' pipelines while
 * one has a key, so a press compiles nothing in front of the player.
 */
public final class GiAbKey extends KeyMapping {
	private static final int CACHE = 0, REUSE = 1, CLAMP = 2;
	private static GiAbKey[] all = new GiAbKey[0];
	private final int which;

	private GiAbKey(String name, int which) {
		super(name, InputConstants.UNKNOWN.getValue(), KeyMapping.Category.GAMEPLAY);
		this.which = which;
	}

	public static KeyMapping[] all() {
		all = new GiAbKey[] {new GiAbKey("Toggle light cache (A/B)", CACHE), new GiAbKey("Toggle shared bounces (A/B)", REUSE),
			new GiAbKey("Toggle calm new light (A/B)", CLAMP)};
		return all.clone();
	}

	/** Whether any of them has a key (GiWarmUp). */
	static boolean bound() {
		for (GiAbKey k : all) if (!k.isUnbound()) return true;
		return false;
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
		String text;
		if (which == CACHE) {
			// the light cache with its bounce part, together, as the page's row (ShadeGiOptions.LIGHT_CACHE)
			boolean on = !Live.b(ShadePixelGi.LIGHT_CACHE, false);
			setCache(on);
			text = state(ShadeLang.t("Caché de luz", "Light cache"), on);
		} else if (which == REUSE) {
			// the quality level gives its default (GiBudget): written either way, so the player's value wins (ShadeGiQuality)
			boolean on = !Live.b(GiTestKey.BOUNCE_SAMPLE_REUSE, false);
			setBoth(GiTestKey.BOUNCE_SAMPLE_REUSE, on);
			text = state(ShadeLang.t("Rebotes suaves", "Smoother bounces"), Live.b(GiTestKey.BOUNCE_SAMPLE_REUSE, false));
		} else {
			// on by default: written either way
			boolean on = !Live.b(ShadePixelGi.YOUNG_CLAMP, true);
			setBoth(ShadePixelGi.YOUNG_CLAMP, on);
			text = state(ShadeLang.t("Filtro de destellos", "Speck filter"), on);
		}
		ShadeSettings.save(mc.gameDirectory.toPath());
		mc.player.sendOverlayMessage(Component.literal(text));
	}

	/**
	 * The light cache and its bounce part, together, as the page's row: the cache's switch, and the bounce part's own property
	 * cleared so that it follows the cache (ShadePixelGi.lightCacheBounce). Writing it false here left the row turning the
	 * cache back on without its bounce part for the rest of the session.
	 */
	static void setCache(boolean on) {
		System.setProperty(ShadePixelGi.LIGHT_CACHE, Boolean.toString(on));
		ShadeSettings.changed(ShadePixelGi.LIGHT_CACHE, on ? "true" : null);
		System.clearProperty(ShadePixelGi.LIGHT_CACHE_BOUNCE);
		ShadeSettings.changed(ShadePixelGi.LIGHT_CACHE_BOUNCE, null);
	}

	private static void setBoth(String key, boolean on) {
		System.setProperty(key, Boolean.toString(on));
		ShadeSettings.changed(key, Boolean.toString(on));
	}

	private static String state(String name, boolean on) {
		return name + ": " + (on ? ShadeLang.t("Sí", "On") : ShadeLang.t("No", "Off"));
	}
}
