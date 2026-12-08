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
import mcopt.metal.mixin.AtlasDoubleAtlasAccess;
import mcopt.metal.mixin.AtlasDoubleSpriteAccess;
import net.minecraft.client.Minecraft;
import net.minecraft.client.renderer.texture.TextureAtlas;
import net.minecraft.resources.Identifier;
import org.lwjgl.system.MemoryStack;
import org.lwjgl.system.MemoryUtil;

/** Parallel labPBR 1.3 atlases. Render thread only; no allocations or lookups per frame once built.
 * Animated materials use their first frame. Height/POM, porosity and SSS are reserved for a later version.
 */
public final class ShadePbr {
	static final String ORE_SPARKLE_KEY = "mcopt.shade.oreShimmer", ORE_RANGE_KEY = "mcopt.shade.oreRange",
		GEM_SPEED_KEY = "mcopt.shade.gemSparkleSpeed";
	static final int GEM_SPEED_DEFAULT = 65, GEM_SPEED_MIN = 25, GEM_SPEED_MAX = 150;
	static final int ORE_RANGE_MIN = 6, ORE_RANGE_MAX = 24, ORE_RANGE_DEFAULT = 18;
	private static final int ORE_MASK_SLOT = 16, ORE_CELL = 16, MAX_ORE_SIZE = 128;
	private record Sprite(Identifier name, int x, int y, int pad, int w, int h) {}
	private record Atlas(int w, int h, int mips, List<Sprite> sprites) {}
	private record Material(Sprite sprite, int[] pixels) {}
	private record GemMask(Sprite sprite, int[] pixels) {}
	private static Atlas pending, current;
	private static long normal, specular;
	private static boolean attempted, oreAttempted, oreMaskReady;
	private static boolean enabled() { return Shade.ENABLED && ShadeConfig.HDR && Live.b("mcopt.shade.pbr", true); }

	public static void atlasUploaded(TextureAtlas atlas) {
		if (!Shade.ENABLED || !atlas.location().getPath().endsWith("atlas/blocks.png")) return;
		AtlasDoubleAtlasAccess a = (AtlasDoubleAtlasAccess) atlas;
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
		if (ShadeConfig.HDR && current != null && !oreAttempted && oreSetting() > 0f) {
			oreAttempted = true;
			uploadGemMask(current);
		}
		// Keep loaded atlases cached when toggled off; only the packed strengths change.
		if (!enabled()) return;
		if (attempted || current == null) return;
		attempted = true;
		long start = System.nanoTime();
		Atlas a = current;
		// Includes both GPU mip chains; refuse giant allocations before loading any images.
		if (a.w > 8192 || a.h > 8192 || (long) a.w * a.h * 4 * 2 * 4 / 3 > 768L * 1024 * 1024) {
			System.out.println("[mcopt] shade: PBR: atlas " + a.w + "x" + a.h + " exceeds 768 MiB budget; skipped");
			return;
		}
		try {
			List<Material> ns = load(a, "_n"), ss = load(a, "_s");
			if (!ns.isEmpty()) normal = upload(a, ns, true);
			if (!ss.isEmpty()) specular = upload(a, ss, false);
			// Each slot needs valid defaults, even when a pack contains only one kind of map.
			if (!ns.isEmpty() || !ss.isEmpty()) {
				if (normal == 0) normal = defaultTexture(true);
				if (specular == 0) specular = defaultTexture(false);
				ShadeRender.resource(7, normal);
				ShadeRender.resource(8, specular);
			}
			System.out.println(String.format(java.util.Locale.ROOT, "[mcopt] shade: PBR: %d normal maps, %d specular maps (atlas %dx%d, %.0f ms)",
				ns.size(), ss.size(), a.w, a.h, (System.nanoTime() - start) / 1e6));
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
	}

	public static boolean active() {
		return enabled() && normal != 0 && (strength("normal") != 0 || strength("specular") > 0 || strength("emission") > 0);
	}

	static float strength(String key) {
		if (!enabled() || normal == 0) return 0;
		float v = Live.f("mcopt.shade.pbr." + key, 1f, 0f, 2f);
		return key.equals("normal") && Live.b("mcopt.shade.pbr.flipY", false) ? -v : v;
	}

	static float oreStrength() {
		return oreMaskReady ? oreSetting() : 0f;
	}

	static float gemSparkleSpeed() {
		return Live.f(GEM_SPEED_KEY, GEM_SPEED_DEFAULT / 100f, GEM_SPEED_MIN / 100f, GEM_SPEED_MAX / 100f);
	}

	static int oreRange() {
		return Math.clamp(Live.i(ORE_RANGE_KEY, ORE_RANGE_DEFAULT), ORE_RANGE_MIN, ORE_RANGE_MAX);
	}

	private static float oreSetting() {
		return Live.f(ORE_SPARKLE_KEY, 0f, 0f, 2f);
	}

	/** Per-grain masks from the active textures of Minecraft gem ore sprites. */
	private static void uploadGemMask(Atlas a) {
		var manager = Minecraft.getInstance().getResourceManager();
		List<GemMask> masks = new ArrayList<>();
		for (Sprite s : a.sprites) {
			String path = s.name.getPath();
			if (!s.name.getNamespace().equals("minecraft") || !path.startsWith("block/")) continue;
			String ore = path.substring(6);
			boolean gem = switch (ore) {
				case "diamond_ore", "deepslate_diamond_ore", "emerald_ore", "deepslate_emerald_ore",
					"lapis_ore", "deepslate_lapis_ore", "redstone_ore", "deepslate_redstone_ore", "nether_quartz_ore" -> true;
				default -> false;
			};
			if (!gem) continue;
			if (s.w != s.h || s.w < ORE_CELL || s.w > MAX_ORE_SIZE || Integer.bitCount(s.w) != 1) continue;
			String texture = "textures/" + path;
			var image = manager.getResource(s.name.withPath(texture + ".png"));
			if (image.isEmpty() || manager.getResource(s.name.withPath(texture + "_s.png")).isPresent()) continue;
			try (var stream = image.get().open(); NativeImage img = NativeImage.read(stream)) {
				if (img.getWidth() != s.w || img.getHeight() != s.h) continue;
				int[] pixels = img.getPixelsABGR();
				boolean any = false;
				for (int i = 0; i < pixels.length; i++) {
					int rgb = pixels[i], r = rgb & 255, g = (rgb >>> 8) & 255, b = (rgb >>> 16) & 255;
					int weight = oreWeight(ore, r, g, b);
					pixels[i] = weight;
					any |= weight > 0;
				}
				if (!any) continue;
				masks.add(new GemMask(s, pixels));
			} catch (Exception e) {
				System.out.println("[mcopt] shade: gem sparkles: skipping " + path + ": " + e);
			}
		}
		if (masks.isEmpty()) {
			System.out.println("[mcopt] shade: gem sparkles: no eligible ore textures");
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
			System.out.println("[mcopt] shade: gem sparkles unavailable: " + e);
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

	private static int oreWeight(String ore, int r, int g, int b) {
		int high = Math.max(r, Math.max(g, b)), low = Math.min(r, Math.min(g, b));
		if (ore.equals("redstone_ore") || ore.equals("deepslate_redstone_ore"))
			return r - Math.max(g, b) > 25 ? 100 + (3 * r / 5) : 0;
		if (ore.equals("nether_quartz_ore")) return 5 * g >= 3 * r ? 100 + (3 * high / 5) : 0;
		// The host is neutral. Coloured grains get stronger sparkles on the brighter texels within each vein.
		return high - low > 20 ? 100 + (3 * high / 5) : 0;
	}

	private static List<Material> load(Atlas a, String suffix) {
		List<Material> out = new ArrayList<>();
		var manager = Minecraft.getInstance().getResourceManager();
		for (Sprite s : a.sprites) {
			var file = s.name.withPath("textures/" + s.name.getPath() + suffix + ".png");
			var resource = manager.getResource(file);
			if (resource.isEmpty()) continue;
			try (var stream = resource.get().open(); NativeImage img = NativeImage.read(stream)) {
				// Limit each image too, including animation strips. Resource packs are untrusted inputs.
				if ((long) img.getWidth() * img.getHeight() > 16L * 1024 * 1024) continue;
				int[] src = img.getPixelsABGR(), dst = new int[s.w * s.h];
				int frameH = Math.min(img.getHeight(), Math.max(1, img.getWidth() * s.h / s.w));
				for (int y = 0; y < s.h; y++) for (int x = 0; x < s.w; x++)
					{ int v = src[(y * frameH / s.h) * img.getWidth() + x * img.getWidth() / s.w];
						// Decode the no-emission sentinel before hardware filtering/mips.
						if (suffix.equals("_s") && (v >>> 24) == 255) v &= 0x00ffffff;
						dst[y * s.w + x] = v; }
				out.add(new Material(s, dst));
			} catch (Exception e) {
				System.out.println("[mcopt] shade: PBR: skipping " + file + ": " + e);
			}
		}
		return out;
	}

	private static long create(int w, int h, int mips, String label) {
		try (MemoryStack stack = MemoryStack.stackPush()) {
			long tex = ShadeNative.textureCpu(ShadeBindings.ctx(), w, h, mips, MemoryUtil.memAddress(stack.UTF8(label)));
			if (tex == 0) throw new IllegalStateException("PBR texture allocation failed");
			return tex;
		}
	}

	private static int empty(boolean n) { return n ? 0xffff8080 : 0x00000000; }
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
