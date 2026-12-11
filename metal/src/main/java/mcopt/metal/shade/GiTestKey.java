// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.shade;

import com.mojang.blaze3d.platform.InputConstants;
import net.minecraft.client.KeyMapping;
import net.minecraft.client.Minecraft;
import net.minecraft.network.chat.Component;

/**
 * Test bindings that A/B the GI_TRY_* switches in a world, and the preview switches. ShadePixelGi reads the switches
 * every frame, history kept. All are unbound until assigned under Controls, so no key changes a switch by accident; the
 * properties work without them.
 */
public final class GiTestKey extends KeyMapping {
	static final String LIGHT_MEMORY = "mcopt.shade.ptgi.try.lightMemory";
	// GI_TRY_FILTER: the temporal filter restarts history that a moved or removed light has left stale.
	static final String FILTER = "mcopt.shade.ptgi.try.filter";
	// GI_TRY_BOUNCE_REUSE: the first bounce is aimed partly at points that returned light before.
	static final String BOUNCE_REUSE = "mcopt.shade.ptgi.try.bounceReuse";
	// GI_TRY_SECOND_PAIR: the second bounce samples lights as the first does. No binding: set the property in
	// config/mcopt.properties.
	static final String SECOND_PAIR = "mcopt.shade.ptgi.test.pairedBounceLights";
	// GI_TRY_MANY_LIGHTS (control bit 25, fixture mask 2): direct light resamples several emitter proposals for its one visibility ray, for scenes with tens
	// to hundreds of lights. Same expected image; a property only, no binding (docs/dev/PTGI_ISOLATION.md).
	static final String MANY_LIGHTS = "mcopt.shade.ptgi.test.manyLights";
	// GI_TEST_SURFACE_PATHS (control bit 14, read only natively): in scenes with surface emitters (lava), light subpaths start from
	// them alone and connect at the receiver and its first bounce. Same expected image; a property only, no binding.
	static final String SURFACE_PATHS = "mcopt.shade.ptgi.test.surfacePaths";
	// GI_TEST_BOUNCE_RESERVOIRS (control bit 15, read only natively): each texel chooses among the first-bounce samples that
	// it and nearby texels found this frame, in a pass of its own (ptgi_reservoirs.metal). Same expected image; a property
	// only, no binding. Not BOUNCE_REUSE above, the older remembered bounces.
	static final String BOUNCE_SAMPLE_REUSE = "mcopt.shade.ptgi.test.bounceReuse";
	// A preview, not a trial: still water and glass mirror terrain and sky by a traced ray (ptgi_water_reflections.metal). It changes
	// the image, so it sits outside the GI_TRY bits (docs/dev/PTGI_ISOLATION.md).
	static final String REFLECTIONS = "mcopt.shade.ptgi.test.reflections";
	// Under it, glass mirrors as well (ptgi_glass_reflections.metal): on unless set false, so glass can be compared off with
	// the water mirror kept.
	static final String GLASS_REFLECTIONS = "mcopt.shade.ptgi.test.reflections.glass";
	// Under it, a glass mirror ray that leaves the traced volume shows the author's sky as his glossy glass shows it (his
	// sky reflection, clouds, aurora and sun glint; ptgi_glass_sky.metal, GiGlassSky): on unless set false (the GI sky).
	static final String GLASS_SKY = "mcopt.shade.ptgi.test.reflections.glassSky";
	// Under it, the entities GI traces ("Mobs and items", ShadeEntityGeometry) in both mirrors: on unless set false. Without
	// traced entities it does nothing.
	static final String MIRROR_MOBS = "mcopt.shade.ptgi.test.reflections.mobs";
	// The glass mirror's grid: 1 the trace grid, 2 half its width and height brought back to it (a quarter of the rays).
	static final String GLASS_SCALE = "mcopt.shade.ptgi.test.reflections.glassScale";
	// Under it, each water and glass mirror texel averages its last 8 frames along the reflected point's path (the hit seen
	// through the mirror, reprojected; a different surface starts it again), so the reflection holds still as the view moves
	// (giMirrorHistory, ptgi_water_reflections.metal): on unless set false (each frame's mirror alone, as before).
	static final String MIRROR_HISTORY = "mcopt.shade.ptgi.test.reflections.history";
	// A test aid: while the view holds still, the raw traced light of every frame is averaged into a converged image
	// (ShadePixelGi.referenceText, mcgireference.h). .bounces=<n> traces deeper paths meanwhile (0: the paths in play).
	static final String REFERENCE = "mcopt.shade.ptgi.test.reference", REFERENCE_BOUNCES = "mcopt.shade.ptgi.test.reference.bounces";
	// A preview, not a trial: sun and moon shafts and lit fog with traced visibility (ptgi_shafts.metal). It changes the image,
	// so it sits outside the GI_TRY bits (docs/dev/PTGI_ISOLATION.md).
	static final String SHAFTS = "mcopt.shade.ptgi.test.shafts";
	// A preview: the near scene hands over to the distant terrain with no raster band and a blended ramp
	// (ptgi_far_band.metal, terrain_own.metal constant 54). Property only, no binding.
	static final String FAR_RANGE = "mcopt.shade.ptgi.test.farRange";
	// A preview too: blurry traced reflections on rough labPBR metals (ptgi_rough_reflections.metal). Property only, no binding.
	static final String ROUGH_REFLECTIONS = "mcopt.shade.ptgi.test.roughReflections";
	// A preview: the sky's fill the trace takes (GiPixelParams.sky) fades through sun height -0.22, where the sky stops adding
	// the sun's scattering and the fill stepped, instead of stepping (ShadeGiSky). The visible sky is untouched. On by default; property only.
	static final String SKY_BLEND = "mcopt.shade.ptgi.test.skyBlend";
	// A preview: reflections and glowing surfaces without a resource pack. Blocks with a built-in surface class
	// (ShadeGiSurfaces) get the rough reflections, and full-cube light sources glow from the texels a built-in mask picks
	// (ShadeGiEmission); a pack's specular and emission maps win where they exist. Property only, no binding.
	static final String MATERIALS = "mcopt.shade.ptgi.test.materials";
	// Previews: the view through still water and the sun under it bend where they change medium (ptgi_refraction.metal,
	// ptgi_water_refraction.metal), and the caustics on the bottom seen through the surface follow the refracted sun and keep
	// the light's mean (water.metal, constant 65). Properties only, no binding.
	static final String REFRACTION = "mcopt.shade.ptgi.test.refraction", CAUSTICS = "mcopt.shade.ptgi.test.caustics";
	private static final int LIGHTS = 0, MOVING = 1, BOUNCES = 2, MIRROR = 3, STILL = 4, SHAFT = 5;
	private final int which;


	private GiTestKey(String name, int key, int which) {
		super(name, key, KeyMapping.Category.GAMEPLAY);
		this.which = which;
	}

	public static KeyMapping[] all() {
		return new KeyMapping[] {
			new GiTestKey("Toggle visibility-aware lights (test)", InputConstants.UNKNOWN.getValue(), LIGHTS),
			new GiTestKey("Toggle faster light changes (test)", InputConstants.UNKNOWN.getValue(), MOVING),
			new GiTestKey("Toggle remembered bounces (test)", InputConstants.UNKNOWN.getValue(), BOUNCES),
			new GiTestKey("Toggle traced reflections (test)", InputConstants.UNKNOWN.getValue(), MIRROR),
			new GiTestKey("Toggle reference image (test)", InputConstants.UNKNOWN.getValue(), STILL),
			new GiTestKey("Toggle traced light shafts (test)", InputConstants.UNKNOWN.getValue(), SHAFT)};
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
		if (which == SHAFT) {
			boolean on = !Live.b(SHAFTS, false);
			set(SHAFTS, on);
			ShadeSettings.save(mc.gameDirectory.toPath());
			mc.player.sendOverlayMessage(Component.literal(state(ShadeLang.t("Rayos de luz trazados (prueba)", "Traced light shafts (test)"), on)));
			return;
		}
		if (which == STILL) {
			boolean on = !Live.b(REFERENCE, false);
			set(REFERENCE, on);
			ShadeSettings.save(mc.gameDirectory.toPath());
			mc.player.sendOverlayMessage(Component.literal(state(ShadeLang.t("Imagen de referencia (prueba)", "Reference image (test)"), on)));
			return;
		}
		if (which == MIRROR) {
			boolean on = !Live.b(REFLECTIONS, false);
			set(REFLECTIONS, on);
			ShadeSettings.save(mc.gameDirectory.toPath());
			mc.player.sendOverlayMessage(Component.literal(state(ShadeLang.t("Reflejos trazados (prueba)", "Traced reflections (test)"), on)));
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
