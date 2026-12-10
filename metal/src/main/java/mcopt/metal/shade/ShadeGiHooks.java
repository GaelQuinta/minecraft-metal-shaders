// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.shade;

import java.util.Set;
import java.util.concurrent.ConcurrentHashMap;

/**
 * Which of path tracing's mixins took (PtgiMixinPlugin.postApply records each one whose hooks all found their place). Their
 * config is not required and its injectors require nothing, so a clash with another mod or a target changed by a game
 * update costs a feature, never the start: a hook path tracing can do without (the HUD and F3 lines, the key, the player's
 * model, explosions, fireworks, entity culling) is just missing; without one of the ESSENTIAL ones path tracing stays off
 * and says why (ShadePathGi.unavailable) rather than tracing a scene that no longer follows the world.
 */
public final class ShadeGiHooks {
	/** Mixins path tracing cannot run without, and the class each changes: block and light updates, leaving a world, the render hook, sprite pixels. */
	private static final String[][] ESSENTIAL = {
		{"PathGiLevelMixin", "net.minecraft.client.multiplayer.ClientLevel"},
		{"PathGiSkyLightMixin", "net.minecraft.client.multiplayer.ClientChunkCache"},
		{"PathGiLevelExtractorMixin", "net.minecraft.client.renderer.extract.LevelExtractor"},
		{"PathGiLevelRendererMixin", "net.minecraft.client.renderer.LevelRenderer"},
		{"GiSpriteAccess", "net.minecraft.client.renderer.texture.SpriteContents"},
	};
	/** The player's model in reflections (ShadePlayerGeometry) reads render types through these. */
	private static final String[] PLAYER_MODEL = {"PathGiPlayerGeometryMixin", "GiRenderTypeAccess", "GiRenderSetupAccess", "GiTextureBindingAccess"};
	private static final String[] PLAYER_MODEL_CLASSES = {"net.minecraft.client.renderer.rendertype.RenderType",
		"net.minecraft.client.renderer.rendertype.RenderSetup", "net.minecraft.client.renderer.rendertype.RenderSetup$TextureBinding"};
	private static final Set<String> APPLIED = ConcurrentHashMap.newKeySet();
	private static volatile String missing; // null: not looked at yet
	private static volatile Boolean playerModel;

	private ShadeGiHooks() {
	}

	/** PtgiMixinPlugin.postApply: mixin (its simple name) is in its target class with every hook in place. */
	public static void applied(String mixin) {
		APPLIED.add(mixin);
	}

	/**
	 * The first essential mixin that did not take, or "" when all did. The first call loads their target classes (a class's
	 * mixins are applied as it loads), so the answer does not depend on what the game happened to load before.
	 */
	static String missing() {
		String m = missing;
		if (m != null) return m;
		m = "";
		for (String[] e : ESSENTIAL) {
			try {
				Class.forName(e[1], false, ShadeGiHooks.class.getClassLoader());
			} catch (Throwable ignored) { // (then its mixin is not recorded either)
			}
			if (!APPLIED.contains(e[0])) {
				m = e[0];
				break;
			}
		}
		if (!m.isEmpty()) System.err.println("[mcopt] Path-traced GI unavailable: its hook " + m + " did not apply (see the mixin warning earlier in the log)");
		missing = m;
		return m;
	}

	/** Whether the player-model hook and the accessors it casts to all took (their classes loaded first, as in missing). */
	public static boolean playerModel() {
		Boolean on = playerModel;
		if (on == null) {
			on = true;
			for (String c : PLAYER_MODEL_CLASSES) {
				try {
					Class.forName(c, false, ShadeGiHooks.class.getClassLoader());
				} catch (Throwable ignored) {
				}
			}
			for (String m : PLAYER_MODEL) on &= APPLIED.contains(m);
			if (!on) System.err.println("[mcopt] Path-traced GI: the player's model in reflections is off (a hook did not apply)");
			playerModel = on;
		}
		return on;
	}
}
