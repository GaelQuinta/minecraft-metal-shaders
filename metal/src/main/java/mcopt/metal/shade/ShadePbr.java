/* Copyright 2026 mcopt-shade contributors.
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy at https://www.apache.org/licenses/LICENSE-2.0
 * Unless required by applicable law or agreed to in writing, software distributed
 * under the License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES OR
 * CONDITIONS OF ANY KIND, either express or implied. See the License for details.
 */
package mcopt.metal.shade;

import com.mojang.blaze3d.platform.NativeImage;
import java.nio.ByteBuffer;
import java.util.ArrayList;
import java.util.List;
import java.util.Locale;
import mcopt.metal.mixin.AtlasDoubleAtlasAccess;
import mcopt.metal.mixin.AtlasDoubleSpriteAccess;
import net.minecraft.client.Minecraft;
import net.minecraft.client.renderer.texture.TextureAtlas;
import net.minecraft.resources.Identifier;
import org.lwjgl.system.MemoryStack;
import org.lwjgl.system.MemoryUtil;

/** Parallel labPBR 1.3 atlases. Render thread only; no allocations or lookups per frame once built.
 * Animated materials use their first frame. Without a pack's map, the built-in materials (BuiltinSpecular, builtinWanted)
 * give the vanilla blocks that should shine a specular map of their own. Porosity, subsurface scattering and the hard-coded
 * metals are read by the shaders through {@link #extra} (ShadeLook.pbr2). A sprite without a specular map reads B = 64
 * (100 % porous, no SSS): it darkens in the rain exactly as the shaders darken every block without a pack.
 */
public final class ShadePbr {
	static final String GEM_SPARKLES_KEY = "mcopt.shade.gemSparkles",
		ORE_SPARKLE_KEY = "mcopt.shade.oreShimmer", ORE_RANGE_KEY = "mcopt.shade.oreRange",
		GEM_SPEED_KEY = "mcopt.shade.gemSparkleSpeed", GEM_SENSITIVITY_KEY = "mcopt.shade.gemSparkleSensitivity",
		ORE_GLOW_KEY = "mcopt.shade.oreGlow",
		ORE_GLOW_STYLE_KEY = "mcopt.shade.oreGlow.style";
	/** Percent, as the menu shows them: what the sparkles get when GEM_SPARKLES_KEY switches them on. */
	static final int GEM_STRENGTH_DEFAULT = 100, GEM_SENSITIVITY_DEFAULT = 50;
	static final int GEM_SPEED_DEFAULT = 65, GEM_SPEED_MIN = 25, GEM_SPEED_MAX = 150;
	static final int ORE_RANGE_MIN = 6, ORE_RANGE_MAX = 32, ORE_RANGE_DEFAULT = 18;
	private static final int ORE_MASK_SLOT = 16, ORE_CELL = 16, MAX_ORE_SIZE = 128;
	/** Sparkle grains across an ore sprite, whatever the pack's resolution (terrain_own.metal soOreEffects: grainScale). */
	private static final int GEM_GRAINS = 16;
	private record Sprite(Identifier name, int x, int y, int pad, int w, int h) {}
	private record Atlas(int w, int h, int mips, List<Sprite> sprites) {}
	private record Material(Sprite sprite, int[] pixels) {}
	private record GemMask(Sprite sprite, int[] pixels) {}
	private static Atlas pending, current;
	private static long normal, specular;
	private static boolean attempted, oreAttempted, oreMaskReady;
	/** The loaded pack had normal maps (POM needs a height; the built-in materials alone bind a flat 1x1 default). */
	private static boolean packNormals;
	/** The loaded pack had specular maps (without any, only the built-in materials fill the specular atlas). */
	private static boolean packSpecular;
	/** The atlases were built with the built-in materials (builtinWanted() then); a change rebuilds them. */
	private static boolean builtinBuilt;
	private static boolean enabled() { return Shade.ENABLED && ShadeConfig.HDR && Live.b("mcopt.shade.pbr", true); }

	// Opaque labPBR reflections are opt-in at startup. Cutout pixels may already have discarded neighbours,
	// so every eligible pixel marches its own ray through the previous frame's depth.
	static final boolean SSR = ShadeConfig.HDR && ShadeConfig.flag("mcopt.shade.pbr.ssr", false);
	private static final boolean SSR_BILATERAL = !"false".equalsIgnoreCase(System.getProperty("mcopt.shade.pbr.ssrBilateral", "true").trim());
	/** March steps per ray plus 3 bisection steps per crossing. */
	private static final int SSR_STEPS = Math.clamp(Integer.getInteger("mcopt.shade.pbr.ssrSteps",
		new int[] {8, 12, 16, 24}[Shade.TIER]), 4, 64);
	/** Taps of the roughness-sized filter at the hit (0 = mirror-sharp reflections whatever the roughness). */
	private static final int SSR_TAPS = Math.clamp(Integer.getInteger("mcopt.shade.pbr.ssrTaps", new int[] {4, 6, 8, 10}[Shade.TIER]), 0, 16);
	private static final float SSR_DIST = Math.clamp(Live.f("mcopt.shade.pbr.ssrDist", 96f), 8f, 256f);

	/** The defines of pbr_ssr.metal for the opaque PBR variants (ShadeMsl.ownFragmentSource); empty with the module off. */
	static String ssrDefines() {
		if (!SSR) return "";
		return "#define SHADE_PBR_SSR\n#define SHADE_PBR_SSR_STEPS " + SSR_STEPS + "\n#define SHADE_PBR_SSR_DIST " + String.format(Locale.ROOT, "%.1f", SSR_DIST)
			+ "\n#define SHADE_PBR_SSR_TAPS " + SSR_TAPS + "\n" + (SSR_BILATERAL ? "#define SHADE_PBR_SSR_BILATERAL\n" : "");
	}

	/**
	 * ShadeLook.pbrSsr (16 bytes at `at`): x strength (mcopt.shade.pbr.ssrStrength, 0..2; 0 = off), y the visibility threshold
	 * (ssrGate, 0.05), z the roughness cut-off (ssrRough, 0.55: labPBR roughness is (1 - smoothness)^2), w the blur scale (ssrBlur, 1).
	 * All zeros unless the module is compiled in and labPBR is active.
	 */
	static void packSsr(ByteBuffer b, int at) {
		float x = 0f, y = 0f, z = 0f, w = 0f;
		if (SSR && enabled()) {
			x = Live.f("mcopt.shade.pbr.ssrStrength", 1f, 0f, 2f);
			y = Live.f("mcopt.shade.pbr.ssrGate", 0.05f, 0.005f, 0.5f);
			z = Live.f("mcopt.shade.pbr.ssrRough", 0.55f, 0.1f, 1f);
			w = Live.f("mcopt.shade.pbr.ssrBlur", 1f, 0.25f, 4f);
		}
		b.putFloat(at, x).putFloat(at + 4, y).putFloat(at + 8, z).putFloat(at + 12, w);
	}

	public static void atlasUploaded(TextureAtlas atlas) {
		if (!Shade.ENABLED || !atlas.location().getPath().endsWith("atlas/blocks.png")) return;
		AtlasDoubleAtlasAccess a = (AtlasDoubleAtlasAccess) atlas;
		if (mcopt.metal.shade.water.ShadeWater.ON && !mcopt.metal.shade.water.ShadeWater.GLOSSY && TextureAtlas.LOCATION_BLOCKS.equals(atlas.location()))
			mcopt.metal.own.OwnTerrain.translucentAtlas(a.mcopt$adSprites());
		List<Sprite> sprites = new ArrayList<>();
		ShadeLook look = ShadeFrameUpdater.look();
		Identifier glowLichen = Identifier.withDefaultNamespace("block/glow_lichen");
		Identifier lavaStill = Identifier.withDefaultNamespace("block/lava_still");
		Identifier lavaFlow = Identifier.withDefaultNamespace("block/lava_flow");
		look.lichenRect(0f, 0f, 0f, 0f);
		look.lavaStillRect(0f, 0f, 0f, 0f);
		look.lavaFlowRect(0f, 0f, 0f, 0f);
		for (var s : a.mcopt$adSprites()) {
			sprites.add(new Sprite(s.contents().name(), s.getX(), s.getY(),
				((AtlasDoubleSpriteAccess) s).mcopt$adPadding(), s.contents().width(), s.contents().height()));
			if (s.contents().name().equals(glowLichen)) look.lichenRect(s.getU0(), s.getV0(), s.getU1(), s.getV1());
			else if (s.contents().name().equals(lavaStill)) look.lavaStillRect(s.getU0(), s.getV0(), s.getU1(), s.getV1());
			else if (s.contents().name().equals(lavaFlow)) look.lavaFlowRect(s.getU0(), s.getV0(), s.getU1(), s.getV1());
		}
		pending = new Atlas(a.mcopt$adWidth(), a.mcopt$adHeight(), a.mcopt$adMaxMip() + 1, List.copyOf(sprites));
		attempted = false;
		// (1.2.7) the waving foliage's class map, from the same sprites (their pixels, padding excluded)
		List<ShadeFoliage.Sprite> foliage = new ArrayList<>(sprites.size());
		for (Sprite s : sprites) foliage.add(new ShadeFoliage.Sprite(s.name().getPath(), s.x() + s.pad(), s.y() + s.pad(), s.w(), s.h()));
		ShadeFoliage.atlasUploaded(pending.w(), pending.h(), foliage);
	}

	/** Called after the resource ring advances, before the frame's strengths are packed. */
	static void frame() {
		if (ShadeBindings.ctx() == 0) return;
		if (pending != null) {
			clear();
			ShadeRender.resource(ORE_MASK_SLOT, 0);
			oreMaskReady = oreAttempted = false;
			current = pending;
			pending = null;
			attempted = false;
		}
		boolean wantOre = oreSetting() > 0f || (oreGlowSetting() > 0f && !oreGlowSoft());
		if (ShadeConfig.HDR && current != null) {
			if (wantOre && !oreAttempted) {
				oreAttempted = true;
				uploadGemMask(current);
			} else if (!wantOre && oreMaskReady) {
				// Release the mask atlas as soon as both ore effects are turned back off.
				ShadeRender.resource(ORE_MASK_SLOT, 0);
				oreMaskReady = oreAttempted = false;
			}
		}
		// Keep loaded atlases cached when toggled off; only the packed strengths change.
		if (!enabled()) return;
		// (built-in materials, live) a change of mcopt.shade.pbr.builtin, or path tracing switched on or off, rebuilds the maps
		if (attempted && current != null && builtinWanted() != builtinBuilt) {
			clear();
			attempted = false;
		}
		if (attempted || current == null) return;
		attempted = true;
		builtinBuilt = builtinWanted(); // (set before any early return: a refused atlas must not be retried every frame)
		long start = System.nanoTime();
		Atlas a = current;
		// Includes both GPU mip chains; refuse giant allocations before loading any images.
		if (a.w > 8192 || a.h > 8192 || (long) a.w * a.h * 4 * 2 * 4 / 3 > 768L * 1024 * 1024) {
			System.out.println("[mcopt] shade: PBR: atlas " + a.w + "x" + a.h + " exceeds 768 MiB budget; skipped");
			return;
		}
		try {
			List<Material> ns = load(a, "_n"), ss = load(a, "_s");
			// (built-in materials) the vanilla blocks with a surface class whose sprites the pack gives no specular map
			List<Material> bs = builtinBuilt ? builtin(a, ss) : List.of();
			List<Material> spec = ss;
			if (!bs.isEmpty()) {
				spec = new ArrayList<>(ss);
				spec.addAll(bs);
			}
			packNormals = !ns.isEmpty();
			packSpecular = !ss.isEmpty();
			if (!ns.isEmpty()) normal = upload(a, ns, true);
			if (!spec.isEmpty()) specular = upload(a, spec, false);
			// Each slot needs valid defaults, even when a pack contains only one kind of map.
			if (!ns.isEmpty() || !spec.isEmpty()) {
				if (normal == 0) normal = defaultTexture(true);
				if (specular == 0) specular = defaultTexture(false);
				ShadeRender.resource(7, normal);
				ShadeRender.resource(8, specular);
			}
			System.out.println(String.format(java.util.Locale.ROOT, "[mcopt] shade: PBR: %d normal maps, %d specular maps, %d built-in (atlas %dx%d, %.0f ms)",
				ns.size(), ss.size(), bs.size(), a.w, a.h, (System.nanoTime() - start) / 1e6));
		} catch (Exception e) {
			clear();
			System.out.println("[mcopt] shade: PBR unavailable: " + e);
		}
	}

	// ---- path-traced GI (ShadeGiPbr, experimental): the loaded pack's specular sprites as decoded pixels ----
	interface SpecularSink { void accept(Identifier sprite, int w, int h, int[] pixels); }
	/** What identifies the specular maps now in use (a new object after a resource reload), or null without any. */
	static Object specularSource() { return enabled() && specular != 0 ? current : null; }
	static void specularSprites(SpecularSink sink) {
		if (current != null) for (Material m : load(current, "_s")) sink.accept(m.sprite.name, m.sprite.w, m.sprite.h, m.pixels);
	}

	private static void clear() {
		ShadeRender.resource(7, 0); ShadeRender.resource(8, 0);
		if (normal != 0) ShadeNative.textureRelease(normal);
		if (specular != 0) ShadeNative.textureRelease(specular);
		normal = specular = 0;
		packNormals = packSpecular = false;
	}

	/**
	 * (realistic, phase B) Built-in materials (mcopt.shade.pbr.builtin, live; default from the quality preset up): vanilla blocks
	 * that should shine (ShadeGiSurfaces' classes: polished stone, quartz, glazed terracotta, metals, gems, obsidian, amethyst,
	 * copper) get specular maps made from their own textures (BuiltinSpecular) wherever the resource pack has none, so they
	 * shine without a pack. Off while path tracing is on: its own built-in materials (mcopt.shade.ptgi.test.materials) and
	 * highlights read the same table, and a raster highlight on top would count the sun twice.
	 */
	static boolean builtinWanted() {
		return Live.b("mcopt.shade.pbr.builtin", builtinDefault()) && !(ShadeExperimental.PTGI && ShadePathGi.enabled());
	}

	/**
	 * The maps hold only the built-in materials (no pack map at all): one tap for the specular map instead of RGSS's four
	 * (ShadeLook.pbr3.w), the built-in maps vary smoothly across a sprite; mcopt.shade.pbr.singleTap still wins either way.
	 */
	static boolean builtinOnly() {
		return enabled() && specular != 0 && !packNormals && !packSpecular;
	}

	/** The built-in materials' default: from the quality preset up (the PBR maps' sampling then reaches every opaque pixel). */
	public static boolean builtinDefault() {
		return Shade.TIER >= 2;
	}

	/**
	 * The built-in materials' specular maps: every sprite of a block whose surface class shines (BuiltinSpecular.green), unless
	 * the pack already gave it a map (packMaps) or the sprite is not in the atlas. A sprite shared by blocks of different
	 * classes takes the first block's (registry order).
	 */
	private static List<Material> builtin(Atlas a, List<Material> packMaps) {
		java.util.Set<Identifier> given = new java.util.HashSet<>();
		for (Material m : packMaps) given.add(m.sprite.name);
		java.util.Map<Identifier, Sprite> inAtlas = new java.util.HashMap<>();
		for (Sprite s : a.sprites) inAtlas.put(s.name, s);
		java.util.Map<Identifier, ShadeGiSurfaces.Surface> classes = new java.util.LinkedHashMap<>();
		var models = Minecraft.getInstance().getModelManager().getBlockStateModelSet();
		var parts = new ArrayList<net.minecraft.client.renderer.block.dispatch.BlockStateModelPart>();
		for (var block : net.minecraft.core.registries.BuiltInRegistries.BLOCK) {
			String path = net.minecraft.core.registries.BuiltInRegistries.BLOCK.getKey(block).getPath();
			ShadeGiSurfaces.Surface surface = ShadeGiSurfaces.byName(path, block.defaultBlockState());
			if (BuiltinSpecular.green(surface) == 0) continue;
			for (var state : block.getStateDefinition().getPossibleStates()) {
				try {
					parts.clear();
					models.get(state).collectParts(net.minecraft.util.RandomSource.create(42), parts);
					for (var part : parts) {
						for (var face : net.minecraft.core.Direction.values())
							for (var quad : part.getQuads(face)) classes.putIfAbsent(quad.materialInfo().sprite().contents().name(), surface);
						for (var quad : part.getQuads(null)) classes.putIfAbsent(quad.materialInfo().sprite().contents().name(), surface);
					}
				} catch (RuntimeException e) {
					// a procedural model without readable sprites: no built-in material
				}
			}
		}
		var manager = Minecraft.getInstance().getResourceManager();
		List<Material> out = new ArrayList<>();
		for (var e : classes.entrySet()) {
			Sprite s = inAtlas.get(e.getKey());
			if (s == null || given.contains(e.getKey())) continue;
			int[] albedo = loadOne(manager, s, "");
			int[] px = albedo == null ? null : BuiltinSpecular.bake(albedo, e.getValue());
			if (px != null) out.add(new Material(s, px));
		}
		return out;
	}

	public static boolean active() {
		return enabled() && normal != 0 && (strength("normal") != 0 || strength("specular") > 0 || strength("emission") > 0);
	}

	static float strength(String key) {
		if (!enabled() || normal == 0) return 0;
		// (built-in materials) no pack normal maps: the flat default would cost the terrain its normal map's taps for nothing
		if (key.equals("normal") && !packNormals) return 0;
		float v = Live.f("mcopt.shade.pbr." + key, 1f, 0f, 2f);
		return key.equals("normal") && Live.b("mcopt.shade.pbr.flipY", false) ? -v : v;
	}

	static float oreStrength() {
		return oreMaskReady ? oreSetting() : 0f;
	}

	public static boolean oreGlowSoft() {
		return "soft".equalsIgnoreCase(Live.s(ORE_GLOW_STYLE_KEY, "veins").trim());
	}

	static float oreGlowStrength() {
		return oreMaskReady && !oreGlowSoft() ? oreGlowSetting() : 0f;
	}

	static float gemSparkleSpeed() {
		return Live.f(GEM_SPEED_KEY, GEM_SPEED_DEFAULT / 100f, GEM_SPEED_MIN / 100f, GEM_SPEED_MAX / 100f);
	}

	/** 0..1: how far a sparkling facet lifts the light that reaches it (terrain_own.metal, SO_GEM_LIFT). 0 = not at all. */
	static float gemSparkleSensitivity() {
		return Live.f(GEM_SENSITIVITY_KEY, GEM_SENSITIVITY_DEFAULT / 100f, 0f, 1f);
	}

	static int oreRange() {
		return Math.clamp(Live.i(ORE_RANGE_KEY, ORE_RANGE_DEFAULT), ORE_RANGE_MIN, ORE_RANGE_MAX);
	}

	/** The sparkles' strength, 0..2: 0 while their switch is off, so the strength keeps its value through it. */
	private static float oreSetting() {
		return Live.b(GEM_SPARKLES_KEY, false) ? Live.f(ORE_SPARKLE_KEY, GEM_STRENGTH_DEFAULT / 100f, 0f, 2f) : 0f;
	}

	private static float oreGlowSetting() {
		return Live.f(ORE_GLOW_KEY, 0f, 0f, 2f);
	}

	/** Per-grain masks from the active textures of Minecraft ore sprites (R = gem sparkles, G = glowing veins). */
	private static void uploadGemMask(Atlas a) {
		var manager = Minecraft.getInstance().getResourceManager();
		List<GemMask> masks = new ArrayList<>();
		for (Sprite s : a.sprites) {
			String path = s.name.getPath();
			if (!s.name.getNamespace().equals("minecraft") || !path.startsWith("block/")) continue;
			String ore = path.substring(6);
			int kind = oreKind(ore);
			if (kind == 0) continue;
			boolean gem = kind == 1;
			if (s.w != s.h || s.w < ORE_CELL || s.w > MAX_ORE_SIZE || Integer.bitCount(s.w) != 1) continue;
			String texture = "textures/" + path;
			var image = manager.getResource(s.name.withPath(texture + ".png"));
			if (image.isEmpty() || manager.getResource(s.name.withPath(texture + "_s.png")).isPresent()) continue;
			try (var stream = image.get().open(); NativeImage img = NativeImage.read(stream)) {
				if (img.getWidth() != s.w || img.getHeight() != s.h) continue;
				int[] pixels = img.getPixelsABGR();
				int[] host = borderHostColor(pixels, s.w, s.h);
				boolean any = false;
				for (int i = 0; i < pixels.length; i++) {
					int rgb = pixels[i], r = rgb & 255, g = (rgb >>> 8) & 255, b = (rgb >>> 16) & 255;
					int sparkle = gem ? oreWeight(ore, r, g, b) : 0;
					int glow = oreGlowWeight(ore, r, g, b, host[0], host[1], host[2]);
					pixels[i] = (sparkle & 255) | ((glow & 255) << 8) | 0xff000000;
					any |= sparkle > 0 || glow > 0;
				}
				if (gem) sparkleGrains(pixels, s.w);
				if (!any) continue;
				masks.add(new GemMask(s, pixels));
			} catch (Exception e) {
				System.out.println("[mcopt] shade: ore masks: skipping " + path + ": " + e);
			}
		}
		if (masks.isEmpty()) {
			System.out.println("[mcopt] shade: ore masks: no eligible ore textures");
			return;
		}
		try {
			long mask = createGemMask(a, masks);
			try {
				ShadeRender.resource(ORE_MASK_SLOT, mask);
				oreMaskReady = true;
			} finally {
				ShadeNative.textureRelease(mask);
			}
		} catch (RuntimeException e) {
			System.out.println("[mcopt] shade: ore masks unavailable: " + e);
		}
	}

	/** A coarse atlas lookup, followed by one native-resolution mask per gem ore. The lookup stores the mask index and the
	 * local pixel offset of the cell, so the atlas can grow without allocating a second full-size texture. */
	private static long createGemMask(Atlas a, List<GemMask> masks) {
		int alignment = a.w | a.h;
		int maskWidth = ORE_CELL, maskHeight = 0;
		for (GemMask material : masks) {
			Sprite s = material.sprite;
			alignment |= (s.x + s.pad) | (s.y + s.pad);
			maskWidth = Math.max(maskWidth, s.w);
			maskHeight += s.h;
		}
		int cell = Math.min(ORE_CELL, Integer.lowestOneBit(alignment));
		while (a.w / cell < maskWidth) cell /= 2;
		int width = a.w / cell, lookupHeight = a.h / cell;
		int height = lookupHeight + maskHeight;
		long bytes = (long) width * height * 4;
		if (bytes > 64L * 1024 * 1024) throw new IllegalStateException("ore lookup exceeds 64 MiB (" + width + "x" + height + ")");
		ByteBuffer pixels = MemoryUtil.memCalloc((int) bytes).order(java.nio.ByteOrder.LITTLE_ENDIAN);
		try {
			int maskY = lookupHeight;
			for (GemMask material : masks) {
				Sprite s = material.sprite;
				int x0 = (s.x + s.pad) / cell, y0 = (s.y + s.pad) / cell;
				int maskRow = 1 + (maskY - lookupHeight) / ORE_CELL;
				for (int y = 0; y < s.h / cell; y++) for (int x = 0; x < s.w / cell; x++) {
					int lookup = maskRow | ((x * cell) << 8) | ((y * cell) << 16) | (s.w << 24);
					pixels.putInt(((y0 + y) * width + x0 + x) * 4, lookup);
				}
				for (int y = 0; y < s.h; y++) for (int x = 0; x < s.w; x++)
					pixels.putInt(((maskY + y) * width + x) * 4, material.pixels[y * s.w + x]);
				maskY += s.h;
			}
			long tex = create(width, height, 1, "mcopt gem masks");
			try {
				ShadeNative.textureUpload(tex, 0, 0, 0, width, height, MemoryUtil.memAddress(pixels), width * 4);
				System.out.println("[mcopt] shade: gem sparkles: " + masks.size() + " masks, " + width + "x" + height
					+ " lookup for " + a.w + "x" + a.h + " atlas");
				return tex;
			} catch (Throwable e) {
				ShadeNative.textureRelease(tex);
				throw e;
			}
		} finally {
			MemoryUtil.memFree(pixels);
		}
	}

	/** One sparkle weight per grain (the R of each texel; pixels as uploadGemMask packs them). The shader draws one facet in
	 * the middle of each grain of 1/16 block, and a pack above 16x fills a grain with several texels. There a grain sparkles
	 * when gem texels fill three quarters or more of its middle half, and every texel of the grain then takes the mean weight
	 * of its gem texels: the facet is whole and evenly lit. Left to each texel's own weight, every grain a gem merely touched
	 * showed a sliver of a facet, cut along the gem's outline. At 16x a grain is one texel and nothing changes. */
	private static void sparkleGrains(int[] pixels, int w) {
		int k = w / GEM_GRAINS;
		if (k <= 1) return;
		int from = k / 4, to = k - k / 4, needed = (3 * (to - from) * (to - from) + 3) / 4;
		for (int gy = 0; gy < GEM_GRAINS; gy++) for (int gx = 0; gx < GEM_GRAINS; gx++) {
			int count = 0, sum = 0, middle = 0;
			for (int y = 0; y < k; y++) for (int x = 0; x < k; x++) {
				int weight = pixels[(gy * k + y) * w + gx * k + x] & 255;
				if (weight == 0) continue;
				count++;
				sum += weight;
				if (x >= from && x < to && y >= from && y < to) middle++;
			}
			int grain = middle >= needed ? Math.round((float) sum / count) : 0;
			for (int y = 0; y < k; y++) for (int x = 0; x < k; x++) {
				int i = (gy * k + y) * w + gx * k + x;
				pixels[i] = (pixels[i] & ~255) | grain;
			}
		}
	}

	/** 1 = gem ore (sparkle + glow), 2 = metallic/nether ore (glow only), 0 = not an ore. */
	private static int oreKind(String ore) {
		return switch (ore) {
			case "diamond_ore", "deepslate_diamond_ore", "emerald_ore", "deepslate_emerald_ore",
				"lapis_ore", "deepslate_lapis_ore", "redstone_ore", "deepslate_redstone_ore", "nether_quartz_ore" -> 1;
			case "gold_ore", "deepslate_gold_ore", "nether_gold_ore", "copper_ore", "deepslate_copper_ore",
				"iron_ore", "deepslate_iron_ore", "ancient_debris_side", "ancient_debris_top" -> 2;
			default -> 0;
		};
	}

	/** Estimates the host stone/deepslate/netherrack RGB from the sprite's perimeter, trimming the highest-chroma half. */
	private static int[] borderHostColor(int[] pixels, int w, int h) {
		int count = 2 * (w + h) - 4;
		int[] border = new int[count], chroma = new int[count];
		int n = 0;
		for (int x = 0; x < w; x++) {
			border[n++] = pixels[x];
			if (h > 1) border[n++] = pixels[(h - 1) * w + x];
		}
		for (int y = 1; y < h - 1; y++) {
			border[n++] = pixels[y * w];
			if (w > 1) border[n++] = pixels[y * w + (w - 1)];
		}
		for (int i = 0; i < n; i++) {
			int p = border[i], r = p & 255, g = (p >>> 8) & 255, b = (p >>> 16) & 255;
			chroma[i] = Math.max(r, Math.max(g, b)) - Math.min(r, Math.min(g, b));
		}
		int[] sorted = chroma.clone();
		java.util.Arrays.sort(sorted, 0, n);
		int cut = sorted[n / 2] + 4;
		long sr = 0, sg = 0, sb = 0;
		int kept = 0;
		for (int i = 0; i < n; i++) {
			if (chroma[i] > cut) continue;
			int p = border[i];
			sr += p & 255;
			sg += (p >>> 8) & 255;
			sb += (p >>> 16) & 255;
			kept++;
		}
		if (kept == 0) return new int[] {120, 120, 120};
		return new int[] {(int) (sr / kept), (int) (sg / kept), (int) (sb / kept)};
	}

	private static int oreWeight(String ore, int r, int g, int b) {
		int high = Math.max(r, Math.max(g, b)), low = Math.min(r, Math.min(g, b));
		if (ore.equals("redstone_ore") || ore.equals("deepslate_redstone_ore"))
			return r - Math.max(g, b) > 25 ? 100 + (3 * r / 5) : 0;
		if (ore.equals("nether_quartz_ore")) return 5 * g >= 3 * r ? 100 + (3 * high / 5) : 0;
		// The host is neutral. Coloured grains get stronger sparkles on the brighter texels within each vein.
		return high - low > 20 ? 100 + (3 * high / 5) : 0;
	}

	/** Per-texel glowing vein weight (0 = host rock, 1..255 = mineral crystal/vein), adapting to resource packs. */
	private static int oreGlowWeight(String ore, int r, int g, int b, int hr, int hg, int hb) {
		int high = Math.max(r, Math.max(g, b)), low = Math.min(r, Math.min(g, b));
		int chroma = high - low;
		int diff = Math.max(Math.abs(r - hr), Math.max(Math.abs(g - hg), Math.abs(b - hb)));
		int luma = (r * 77 + g * 150 + b * 29) >> 8;
		int hostLuma = (hr * 77 + hg * 150 + hb * 29) >> 8;
		float w;
		switch (ore) {
			case "redstone_ore", "deepslate_redstone_ore" -> {
				int red = r - Math.max(g, b);
				if (red <= 24) return 0;
				w = Math.min(1f, (red - 20f) / 95f) * (0.55f + 0.45f * r / 255f);
			}
			case "nether_quartz_ore" -> {
				if (5 * g < 3 * r || luma - hostLuma < 18) return 0;
				w = Math.min(1f, (luma - hostLuma - 14f) / 95f) * 0.62f;
			}
			case "nether_gold_ore" -> {
				int warm = Math.min(r - b, g - b);
				if (warm <= 24 || luma - hostLuma < 18) return 0;
				w = Math.min(1f, (warm - 20f) / 100f) * (0.55f + 0.45f * high / 255f) * 0.92f;
			}
			case "iron_ore", "deepslate_iron_ore" -> {
				// Iron veins are warmer and brighter than grey stone/deepslate; keep their glow subtle and metallic.
				if (r - b < 10 || diff < 18 || luma < hostLuma + 8) return 0;
				w = Math.min(1f, (diff - 14f) / 80f) * (0.5f + 0.5f * high / 255f) * 0.52f;
			}
			case "ancient_debris_side", "ancient_debris_top" -> {
				if (luma - hostLuma < 14) return 0;
				w = Math.min(1f, (luma - hostLuma - 12f) / 65f) * 0.45f;
			}
			case "copper_ore", "deepslate_copper_ore" -> {
				if (chroma <= 22 && diff <= 36) return 0;
				w = Math.min(1f, (Math.max(chroma, diff) - 20f) / 95f) * (0.55f + 0.45f * high / 255f) * 0.88f;
			}
			default -> {
				// Diamond, emerald, lapis, gold: vivid mineral crystals against neutral stone/deepslate.
				if (chroma <= 22 || diff <= 22) return 0;
				w = Math.min(1f, (chroma - 18f) / 90f) * (0.55f + 0.45f * high / 255f);
			}
		}
		return Math.clamp(Math.round(w * 255f), 0, 255);
	}

	/**
	 * A strength of the material model's later parts (mcopt.shade.pbr.KEY, live: metals, porosity, sss, ssr): 0 without loaded
	 * maps or with the specular maps' strength at 0; else the key's value (true = 1), def when unset.
	 */
	static float extra(String key, boolean def) {
		if (!enabled() || normal == 0 || strength("specular") <= 0f) return 0f;
		String k = "mcopt.shade.pbr." + key;
		boolean on = Live.b(k, def); // true / false, or def for a number or nothing
		return Live.f(k, on ? 1f : 0f, 0f, 2f); // a number wins
	}

	/** Parallax occlusion mapping's default: the ultra preset, or the Realistic style (its own profile sets ultra). */
	public static boolean pomDefault() {
		return Shade.TIER >= 3 || Realistic.style();
	}

	/** POM's depth in blocks this frame (ShadeLook.pom.x), 0 = off. */
	private static float pomDepth() {
		boolean on = enabled() && normal != 0 && packNormals && strength("normal") != 0f && Live.b("mcopt.shade.pbr.pom", pomDefault());
		float k = on ? Live.f("mcopt.shade.pbr.pom", 1f, 0f, 2f) : 0f;
		return k * Live.f("mcopt.shade.pbr.pomDepth", 0.25f, 0f, 1f);
	}

	/**
	 * POM is on this frame (ShadeLook.pom.x > 0): own terrain's opaque stage then takes the variant with its code
	 * (ShadeMsl.PBR_POM, ShadeTerrain.frame); without, the code is compiled out.
	 */
	public static boolean pomActive() {
		return pomDepth() > 0f;
	}

	/**
	 * (realistic, POM) ShadeLook.pom: x the height map's depth in blocks (0 = off: no loaded normal maps, their strength at 0, or
	 * mcopt.shade.pbr.pom false; a number there scales mcopt.shade.pbr.pomDepth, 0.25 blocks, labPBR's usual), y the march's
	 * steps at a grazing view (mcopt.shade.pbr.pomSteps, 32; a quarter of them looking straight on), z the distance it fades out
	 * by (mcopt.shade.pbr.pomDistance, 24 blocks), w the height map's self-shadowing (mcopt.shade.pbr.pomShadow, 1; 0 = none).
	 * All live.
	 */
	static void pom(float[] out) {
		out[0] = pomDepth();
		out[1] = Live.f("mcopt.shade.pbr.pomSteps", 32f, 4f, 64f);
		out[2] = Live.f("mcopt.shade.pbr.pomDistance", 24f, 4f, 64f);
		out[3] = Live.f("mcopt.shade.pbr.pomShadow", 1f, 0f, 1f);
	}

	private static List<Material> load(Atlas a, String suffix) {
		List<Material> out = new ArrayList<>();
		var manager = Minecraft.getInstance().getResourceManager();
		for (Sprite s : a.sprites) {
			int[] dst = loadOne(manager, s, suffix);
			if (dst != null) out.add(new Material(s, dst));
		}
		return out;
	}

	/** The sprite's `<name><suffix>.png` at the sprite's size (an animation strip's first frame), or null without one. */
	private static int[] loadOne(net.minecraft.server.packs.resources.ResourceManager manager, Sprite s, String suffix) {
		var file = s.name.withPath("textures/" + s.name.getPath() + suffix + ".png");
		var resource = manager.getResource(file);
		if (resource.isEmpty()) return null;
		try (var stream = resource.get().open(); NativeImage img = NativeImage.read(stream)) {
			// Limit each image too, including animation strips. Resource packs are untrusted inputs.
			if ((long) img.getWidth() * img.getHeight() > 16L * 1024 * 1024) return null;
			int[] src = img.getPixelsABGR(), dst = new int[s.w * s.h];
			int frameH = Math.min(img.getHeight(), Math.max(1, img.getWidth() * s.h / s.w));
			for (int y = 0; y < s.h; y++) for (int x = 0; x < s.w; x++)
				{ int v = src[(y * frameH / s.h) * img.getWidth() + x * img.getWidth() / s.w];
					// Decode the no-emission sentinel before hardware filtering/mips.
					if (suffix.equals("_s") && (v >>> 24) == 255) v &= 0x00ffffff;
					dst[y * s.w + x] = v; }
			return dst;
		} catch (Exception e) {
			System.out.println("[mcopt] shade: PBR: skipping " + file + ": " + e);
			return null;
		}
	}

	private static long create(int w, int h, int mips, String label) {
		try (MemoryStack stack = MemoryStack.stackPush()) {
			long tex = ShadeNative.textureCpu(ShadeBindings.ctx(), w, h, mips, MemoryUtil.memAddress(stack.UTF8(label)));
			if (tex == 0) throw new IllegalStateException("PBR texture allocation failed");
			return tex;
		}
	}

	private static int empty(boolean n) { return n ? 0xffff8080 : 0x00400000; }
	private static long defaultTexture(boolean n) {
		long tex = create(1, 1, 1, "mcopt PBR default");
		ByteBuffer b = MemoryUtil.memAlloc(4);
		try { b.order(java.nio.ByteOrder.LITTLE_ENDIAN).putInt(0, empty(n));
			ShadeNative.textureUpload(tex, 0, 0, 0, 1, 1, MemoryUtil.memAddress(b), 4);
		} finally { MemoryUtil.memFree(b); }
		return tex;
	}

	private static long upload(Atlas a, List<Material> maps, boolean n) {
		long tex = create(a.w, a.h, a.mips, n ? "mcopt labPBR normals" : "mcopt labPBR specular");
		try {
			List<int[]> pixels = new ArrayList<>();
			for (Material m : maps) pixels.add(m.pixels);
			for (int level = 0; level < a.mips; level++) {
				int w = Math.max(1, a.w >> level), h = Math.max(1, a.h >> level);
				ByteBuffer b = MemoryUtil.memAlloc(w * h * 4).order(java.nio.ByteOrder.LITTLE_ENDIAN);
				try {
					for (int i = 0; i < w * h; i++) b.putInt(i * 4, empty(n));
					for (int i = 0; i < maps.size(); i++) {
						Sprite s = maps.get(i).sprite;
						int sw = Math.max(1, s.w >> level), sh = Math.max(1, s.h >> level);
						int x0 = (s.x + s.pad) >> level, y0 = (s.y + s.pad) >> level;
						int pad = s.pad >> level;
						int[] p = pixels.get(i);
						for (int y = Math.max(0, y0 - pad); y < Math.min(h, y0 + sh + pad); y++)
							for (int x = Math.max(0, x0 - pad); x < Math.min(w, x0 + sw + pad); x++)
								b.putInt((y * w + x) * 4, p[Math.clamp(y-y0, 0, sh-1) * sw + Math.clamp(x-x0, 0, sw-1)]);
						if (level + 1 < a.mips) pixels.set(i, mip(p, sw, sh, n));
					}
					ShadeNative.textureUpload(tex, level, 0, 0, w, h, MemoryUtil.memAddress(b), w * 4);
				} finally { MemoryUtil.memFree(b); }
			}
			return tex;
		} catch (Throwable e) { ShadeNative.textureRelease(tex); throw e; }
	}

	/** Sprite-local mips avoid bleeding. Decode emission's 255 sentinel before filtering. */
	static int[] mip(int[] p, int w, int h, boolean normal) {
		int nw = Math.max(1, w / 2), nh = Math.max(1, h / 2);
		int[] out = new int[nw * nh];
		for (int y = 0; y < nh; y++) for (int x = 0; x < nw; x++) {
			int[] sum = new int[4];
			double sx = 0, sy = 0, sz = 0;
			for (int yy = 0; yy < 2; yy++) for (int xx = 0; xx < 2; xx++) {
				int v = p[Math.min(h-1, y*2+yy)*w + Math.min(w-1, x*2+xx)];
				if (normal) {
					double nx = (v & 255)/127.5-1, ny = ((v>>>8)&255)/127.5-1;
					sx += nx; sy += ny; sz += Math.sqrt(Math.max(0,1-nx*nx-ny*ny));
				}
				for (int c = 0; c < 4; c++) { int q = (v >>> (c*8)) & 255;
					sum[c] += q; }
			}
			int r = (sum[0]+2)/4, g = (sum[1]+2)/4, b = (sum[2]+2)/4, a = (sum[3]+2)/4;
			if (normal) {
				double len = Math.sqrt(sx*sx+sy*sy+sz*sz);
				if (len > 1e-8) { r = (int)Math.round((sx/len+1)*127.5); g = (int)Math.round((sy/len+1)*127.5); }
			} else {
				// G >= 230 is a material ID, not a scalar F0: keep the nearest material's category at boundaries.
				int first = (p[Math.min(h-1,y*2)*w + Math.min(w-1,x*2)] >>> 8) & 255;
				if (first >= 230 || g >= 230) g = first;

			}
			out[y*nw+x] = r | (g<<8) | (b<<16) | (a<<24);
		}
		return out;
	}
}
