// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.shade;

/**
 * (realistic, phase B: built-in materials; docs/shader-bible.md E12, docs/dev/REALISTIC.md) labPBR specular pixels for a
 * vanilla sprite that no resource pack gives a specular map: what ShadePbr would have loaded from a `_s.png`, made from the
 * sprite's own albedo and the surface class of the block it belongs to (ShadeGiSurfaces.Surface: F0 and roughness from
 * refractive indices and measured metals, the table path tracing already uses). Polished stone, quartz, glazed terracotta,
 * metals, gems, obsidian, amethyst and copper then shine without a pack (sun highlight, environment and screen reflections,
 * less darkening in the rain); every other sprite keeps "no specular" and costs nothing beyond the maps' sampling.
 *
 * Game-free (tools/shade/PbrMipCheck runs it without Minecraft): pixels are ints as NativeImage.getPixelsABGR gives them
 * (R in the low byte, A in the high byte) and as ShadePbr uploads them (RGBA8).
 */
final class BuiltinSpecular {
	/** labPBR blue for the polished dielectrics: porosity 8 / 64 (0 would read as "not given", REALISTIC.md phase 1). */
	static final int POLISHED_POROSITY = 8;
	/** What a texel without data holds (ShadePbr.empty(false): no F0, B 64 = as porous as a block without a pack). */
	static final int EMPTY = 0x00400000;
	/** How far a texel's smoothness moves with its luminance against the sprite's mean: up (polish, sheen), down (cracks). */
	static final float SMOOTHER = 0.08f, ROUGHER = 0.20f;

	private BuiltinSpecular() {}

	/**
	 * labPBR green for a surface: linear F0 x 255 for a dielectric (1..229); a hard-coded metal's id for iron (230), gold (231)
	 * and copper (234), which the shaders treat as "the albedo is F0" unless mcopt.shade.pbr.metals asks for their n, k; 255
	 * (an albedo-coloured conductor) for the metals without an id (netherite, weathered copper: patina over metal); 0 for none.
	 * Water, ice and glass get none: they are translucent and have reflections of their own.
	 */
	static int green(ShadeGiSurfaces.Surface s) {
		return switch (s) {
			case NONE, WATER, ICE, PACKED_ICE, BLUE_ICE, GLASS, TERRACOTTA, CONCRETE, MUD -> 0;
			case IRON, CAST_IRON -> 230;
			case GOLD -> 231;
			case COPPER, WAXED_COPPER, EXPOSED_COPPER, WAXED_EXPOSED_COPPER -> 234;
			case WEATHERED_COPPER, WAXED_WEATHERED_COPPER, NETHERITE -> 255;
			default -> Math.clamp(Math.round(Math.max(s.red, Math.max(s.green, s.blue)) * 255f), 1, 229);
		};
	}

	/**
	 * The sprite's specular pixels from its albedo (both w x h, ABGR ints) for surface s; null for a class that gets none or a
	 * sprite with no opaque texel. R: smoothness, the class' 1 - roughness moved by each texel's luminance against the
	 * sprite's mean (at most SMOOTHER up for brighter texels, ROUGHER down for darker ones: a polished face keeps its grain,
	 * a metal block's seams and rivets turn matte); G: green(s); B: POLISHED_POROSITY for dielectrics, 0 for metals (they never
	 * soak); A: 0, no emission. Texels under half alpha get EMPTY.
	 */
	static int[] bake(int[] albedo, ShadeGiSurfaces.Surface s) {
		int g = green(s);
		if (g == 0 || albedo.length == 0) return null;
		float[] y = new float[albedo.length];
		double sum = 0;
		int n = 0;
		for (int i = 0; i < albedo.length; i++) {
			int v = albedo[i];
			if ((v >>> 24) < 128) {
				y[i] = -1f;
				continue;
			}
			y[i] = luminance(v);
			sum += y[i];
			n++;
		}
		if (n == 0) return null;
		float mean = Math.max((float) (sum / n), 1e-4f), base = 1f - s.roughness;
		int b = g >= 230 ? 0 : POLISHED_POROSITY;
		int[] out = new int[albedo.length];
		for (int i = 0; i < albedo.length; i++) {
			if (y[i] < 0f) {
				out[i] = EMPTY;
				continue;
			}
			float shift = Math.clamp(0.25f * (y[i] / mean - 1f), -ROUGHER, SMOOTHER);
			int r = Math.round(Math.clamp(base + shift, 0f, 1f) * 255f);
			out[i] = r | g << 8 | b << 16;
		}
		return out;
	}

	/** Linear luminance (Rec. 709) of an ABGR int's sRGB colour. */
	static float luminance(int v) {
		return 0.2126f * linear(v & 255) + 0.7152f * linear((v >>> 8) & 255) + 0.0722f * linear((v >>> 16) & 255);
	}

	private static float linear(int c) {
		float x = c / 255f;
		return x <= 0.04045f ? x / 12.92f : (float) Math.pow((x + 0.055f) / 1.055f, 2.4f);
	}
}
