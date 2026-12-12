// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.shade;

import java.util.Map;
import net.minecraft.resources.Identifier;

/**
 * Built-in emission masks for vanilla light sources (mcopt.shade.ptgi.test.materials, docs/dev/PTGI_ISOLATION.md): which
 * texels of a full-cube emitter glow. Without them a glowing block emits the same light from every texel of every exposed
 * face, its back and its dark crust included, and shows that glow over its whole face. With a mask, ray hits, light
 * samples and the visible surface take emission only from the glowing texels, through the per-texel path a labPBR pack's
 * emission map already uses (emission code 3 in the cell; ShadeGiMaterials).
 *
 * Each mask is derived from the vanilla texture when the GI materials are built, by one rule per family on the texel's
 * sRGB colour: value V = max(r, g, b), saturation S = (max - min) / max, luma Y = .299 r + .587 g + .114 b, and
 * mask = smoothstep(v0, v1, V or Y) * smoothstep(s0, s1, S), opaque texels only. Measured on the vanilla 16x16 textures:
 *  - VEINS (magma, redstone ore lit, crying obsidian, a charged respawn anchor's top): saturated and not dark,
 *    V .35-.55, S .45-.65. Magma's orange veins 43% of the face, redstone ore's red specks 14%, crying obsidian's purple
 *    streaks 21%.
 *  - FIRE (a lit furnace's, smoker's, blast furnace's front): bright warm flame, V .60-.80, S .30-.50, red above blue
 *    by 40/255. The flame 11%, 11% and 5% of the face; the stone around it nothing.
 *  - LANTERN (jack o'lantern, lit copper bulbs): the light behind a carved or glazed face, luma .62-.72 and warm. The
 *    jack o'lantern's face 35% (its orange rind, luma .55, none), a bulb's lit panes 42%.
 *  - FRAMED (redstone lamp, glowstone): everything but the dark frame or cracks, V .30-.50. The lamp's panes 53%,
 *    glowstone 94%.
 * Sea lanterns, shroomlights and froglights glow over their whole face and keep the uniform emitter, as do the
 * light sources that are not full cubes (torches, lanterns, campfires, candles, glow lichen: point lights).
 *
 * A pack wins: a sprite the loaded pack gives a specular map keeps the pack's emission (or none) and gets no built-in
 * mask (ShadeGiPbr). Which blocks glow, how brightly and in what colour stay the mod's: only blocks that already emit
 * light (BlockState.getLightEmission) take a mask, and each glowing face emits on average exactly what that face of the
 * uniform emitter emitted, in its colour (the light level's power in ColorLights' colour; giAuthoredPower emits mask
 * times the uniform emission over the mask's mean). The mask only decides which texels carry that light: a furnace lights
 * what is in front of it from its low fire, its back and sides stay dark; magma's light comes from its cracks. On the
 * visible face only the glowing texels show the switch-off glow; the others are lit like any surface (ptgi_compose.metal).
 */
final class ShadeGiEmission {
	private record Family(float v0, float v1, float s0, float s1, boolean luma, boolean warm) {}
	private static final Family VEINS = new Family(.35f, .55f, .45f, .65f, false, false),
		FIRE = new Family(.60f, .80f, .30f, .50f, false, true),
		LANTERN = new Family(.62f, .72f, 0, 0, true, true),
		FRAMED = new Family(.30f, .50f, 0, 0, false, false);
	private static final Map<String, Family> SPRITES = Map.ofEntries(
		Map.entry("block/magma", VEINS), Map.entry("block/redstone_ore", VEINS), Map.entry("block/deepslate_redstone_ore", VEINS),
		Map.entry("block/crying_obsidian", VEINS), Map.entry("block/respawn_anchor_top", VEINS),
		Map.entry("block/furnace_front_on", FIRE), Map.entry("block/smoker_front_on", FIRE),
		Map.entry("block/blast_furnace_front_on", FIRE),
		Map.entry("block/jack_o_lantern", LANTERN), Map.entry("block/copper_bulb_lit", LANTERN),
		Map.entry("block/copper_bulb_lit_powered", LANTERN), Map.entry("block/exposed_copper_bulb_lit", LANTERN),
		Map.entry("block/exposed_copper_bulb_lit_powered", LANTERN), Map.entry("block/weathered_copper_bulb_lit", LANTERN),
		Map.entry("block/weathered_copper_bulb_lit_powered", LANTERN), Map.entry("block/oxidized_copper_bulb_lit", LANTERN),
		Map.entry("block/oxidized_copper_bulb_lit_powered", LANTERN),
		Map.entry("block/redstone_lamp_on", FRAMED), Map.entry("block/glowstone", FRAMED));
	private static Boolean seen;

	private ShadeGiEmission() {}

	/** The switch, read live; a change rebuilds the GI materials (ShadeGiPbr's revision), so masks come and go with it. */
	static boolean enabled() { return Live.b(GiTestKey.MATERIALS, false); }

	/** Once a frame, before the materials are checked for a reload. */
	static void sync() {
		boolean on = enabled();
		if (seen != null && seen != on) ShadeGiPbr.changed();
		seen = on;
	}

	/**
	 * The built-in mask of a sprite at the transport texture's size (w x h texels sampled at their centres from the source
	 * image, as ShadeGiTextures stores the colours), or null: switch off, no family, a pack's specular map, or no texel
	 * that glows. pixel(x, y) returns the source image's ARGB.
	 */
	static byte[] mask(Identifier sprite, int srcW, int srcH, int w, int h, java.util.function.IntBinaryOperator pixel) {
		if (!enabled() || ShadeGiPbr.specularMap(sprite)) return null;
		// The vanilla textures' masks: another mod's block/glowstone is not vanilla glowstone.
		Family family = Identifier.DEFAULT_NAMESPACE.equals(sprite.getNamespace()) ? SPRITES.get(sprite.getPath()) : null;
		if (family == null) return null;
		byte[] mask = new byte[w * h];
		boolean any = false;
		for (int y = 0; y < h; y++)
			for (int x = 0; x < w; x++) {
				int argb = pixel.applyAsInt((2 * x + 1) * srcW / (2 * w), (2 * y + 1) * srcH / (2 * h));
				int value = Math.round(255 * texel(family, argb));
				mask[x + y * w] = (byte) value;
				any |= value > 0;
			}
		return any ? mask : null;
	}

	private static float texel(Family family, int argb) {
		if ((argb >>> 24) < 128) return 0;
		int r = argb >> 16 & 255, g = argb >> 8 & 255, b = argb & 255;
		if (family.warm && r <= b + 40) return 0;
		float max = Math.max(r, Math.max(g, b)) / 255f, min = Math.min(r, Math.min(g, b)) / 255f;
		float level = family.luma ? (.299f * r + .587f * g + .114f * b) / 255f : max;
		float m = smooth(family.v0, family.v1, level);
		if (family.s1 > 0) m *= smooth(family.s0, family.s1, max > 0 ? (max - min) / max : 0);
		return m;
	}

	private static float smooth(float a, float b, float v) {
		float t = Math.clamp((v - a) / (b - a), 0f, 1f);
		return t * t * (3 - 2 * t);
	}
}
