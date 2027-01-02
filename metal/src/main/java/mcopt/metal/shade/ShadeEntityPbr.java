/* Copyright 2026 mcopt-shade contributors.
 * Licensed under the Apache License, Version 2.0.
 * https://www.apache.org/licenses/LICENSE-2.0
 */
package mcopt.metal.shade;

import com.mojang.blaze3d.platform.NativeImage;
import com.mojang.renderpearl.api.textures.GpuTexture;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.WeakHashMap;
import net.minecraft.client.Minecraft;
import net.minecraft.client.renderer.texture.TextureHandle;
import net.minecraft.client.renderer.texture.TextureManager;
import net.minecraft.resources.Identifier;
import org.lwjgl.system.MemoryUtil;

/**
 * The _n / _s (labPBR) and _e (emissive) maps of whatever an entity or item draw samples: a mob's own texture, the items
 * atlas or the blocks atlas. Built on first use, kept until the next resource reload. Render thread only.
 */
public final class ShadeEntityPbr {
	/** mob: a texture of its own, not an atlas. */
	private record Maps(long normal, long specular, long emissive, boolean mob) {}
	private static final Maps NONE = new Maps(0, 0, 0, false);
	/** The blocks atlas: its normal and specular maps are the terrain's, looked up at each bind (they are built lazily). */
	private static final Maps BLOCKS = new Maps(-1, -1, -1, false);
	private static long blockEmissive;
	private static final Map<GpuTexture, Maps> CACHE = new WeakHashMap<>();
	private static final Map<Identifier, Maps> BY_NAME = new HashMap<>();
	private static final Map<Integer, Long> CONFIGS = new HashMap<>();
	private static final List<Long> OWNED = new ArrayList<>();
	private static final Map<Identifier, ShadePbr.Atlas> ATLASES = new HashMap<>();
	private static long dummy;

	private static final boolean ETF = net.fabricmc.loader.api.FabricLoader.getInstance().isModLoaded("entity_texture_features");

	/** Once per texture and reload, so that a missing map can be traced to the name the game draws with. */
	private static void log(Identifier id, Maps m) {
		System.out.println("[mcopt] shade: entity PBR: " + id + " normal=" + (m.normal != 0) + " specular=" + (m.specular != 0) + " emissive=" + (m.emissive != 0));
	}

	private ShadeEntityPbr() {
	}

	static void atlas(Identifier location, ShadePbr.Atlas atlas) {
		ATLASES.put(location, atlas);
	}

	static void reset() {
		for (long t : OWNED) ShadeNative.textureRelease(t);
		OWNED.clear();
		for (long t : CONFIGS.values()) ShadeNative.textureRelease(t);
		CONFIGS.clear();
		blockEmissive = 0;
		CACHE.clear();
		BY_NAME.clear();
	}

	/** The four textures for fragment slots 40..43: normals, specular, emissive, settings. */
	public static long[] maps(GpuTexture texture) {
		if (dummy == 0) dummy = texel(0);
		Maps m = NONE;
		if (ShadePbr.enabled()) {
			m = CACHE.get(texture);
			if (m == null) {
				m = find(texture);
				CACHE.put(texture, m);
			}
			if (m == BLOCKS) m = new Maps(ShadePbr.blockNormals(), ShadePbr.blockSpecular(), blockEmissive, false);
		}
		long n = m.normal, s = m.specular;
		int flags = (n != 0 ? 1 : 0) | (s != 0 ? 2 : 0) | (m.emissive != 0 ? 4 : 0)
			| (Live.b("mcopt.shade.pbr.flipY", false) ? 8 : 0);
		if ((flags & 7) == 0) return new long[] {dummy, dummy, dummy, dummy};
		int emission = byteOf("emission");
		if (m.mob) {
			// Entity Texture Features draws a texture's _e layer itself (on the animated model, with Fresh Animations):
			// glowing here as well showed every eye twice.
			if (ETF && m.emissive != 0) emission = 0;
			else emission = Math.min(255, Math.round(emission * Live.f("mcopt.shade.entityPbr.emission", 1f, 0f, 2f)));
		}
		int cfg = byteOf("normal") | byteOf("specular") << 8 | emission << 16 | flags << 24;
		Long c = CONFIGS.get(cfg);
		if (c == null) CONFIGS.put(cfg, c = texel(cfg));
		return new long[] {n != 0 ? n : dummy, s != 0 ? s : dummy, m.emissive != 0 ? m.emissive : dummy, c};
	}

	private static int byteOf(String key) {
		return Math.round(Live.f("mcopt.shade.pbr." + key, 1f, 0f, 2f) * 127.5f);
	}

	private static long texel(int abgr) {
		long tex = ShadePbr.create(1, 1, 1, "mcopt entity PBR texel");
		ByteBuffer b = MemoryUtil.memAlloc(4).order(ByteOrder.LITTLE_ENDIAN);
		try {
			b.putInt(0, abgr);
			ShadeNative.textureUpload(tex, 0, 0, 0, 1, 1, MemoryUtil.memAddress(b), 4);
		} finally {
			MemoryUtil.memFree(b);
		}
		return tex;
	}

	/** Which of the game's textures this is, by identity in the texture manager (its map is found by type, not by name). */
	private static Identifier nameOf(GpuTexture texture) {
		try {
			TextureManager manager = Minecraft.getInstance().getTextureManager();
			for (var field : TextureManager.class.getDeclaredFields()) {
				if (!Map.class.isAssignableFrom(field.getType())) continue;
				field.setAccessible(true);
				for (Object key : new ArrayList<>(((Map<?, ?>) field.get(manager)).keySet())) {
					if (!(key instanceof Identifier id)) continue;
					try {
						TextureHandle handle = manager.getTexture(id);
						if (handle != null && handle.textureView().texture() == texture) return id;
					} catch (IllegalStateException | NullPointerException notLoaded) {
						// a texture without its GPU object yet
					}
				}
			}
		} catch (ReflectiveOperationException e) {
			System.out.println("[mcopt] shade: entity PBR: " + e);
		}
		return null;
	}

	private static Maps find(GpuTexture texture) {
		Identifier id = nameOf(texture);
		if (id == null || !id.getPath().endsWith(".png")) return NONE;
		Maps known = BY_NAME.get(id);
		if (known != null) return known;
		try {
			Maps m;
			if (id.getPath().equals("textures/atlas/blocks.png")) {
				ShadePbr.Atlas a = ShadePbr.blockAtlas();
				blockEmissive = a == null ? 0 : atlas(a, "_e", null);
				m = BLOCKS;
			} else if (ATLASES.containsKey(id)) {
				ShadePbr.Atlas a = ATLASES.get(id);
				m = new Maps(atlas(a, "_n", null), atlas(a, "_s", null), atlas(a, "_e", null), false);
				log(id, m);
			} else {
				m = single(id);
			}
			BY_NAME.put(id, m);
			return m;
		} catch (Exception e) {
			System.out.println("[mcopt] shade: entity PBR: skipping " + id + ": " + e);
			BY_NAME.put(id, NONE);
			return NONE;
		}
	}

	/** One map of an atlas (the sprites that have it), 0 if none has. */
	private static long atlas(ShadePbr.Atlas a, String suffix, Map<ShadePbr.Sprite, int[]> normals) {
		if (a.w() > 8192 || a.h() > 8192) return 0;
		List<ShadePbr.Material> found = ShadePbr.load(a, suffix);
		if (found.isEmpty()) return 0;
		ShadePbr.Atlas sized = suffix.equals("_e") ? new ShadePbr.Atlas(a.w(), a.h(), 1, a.sprites()) : a;
		long tex = ShadePbr.upload(sized, found, suffix.equals("_n"), normals == null ? Map.of() : normals);
		OWNED.add(tex);
		return tex;
	}

	/** A texture of its own (a mob, armour, a chest...): textures/x.png has textures/x_n.png, _s and _e beside it. */
	private static Maps single(Identifier id) throws Exception {
		Maps m = new Maps(map(id, "_n"), map(id, "_s"), map(id, "_e"), true);
		log(id, m);
		return m;
	}

	private static long map(Identifier id, String suffix) throws Exception {
		String path = id.getPath();
		var resource = Minecraft.getInstance().getResourceManager()
			.getResource(id.withPath(path.substring(0, path.length() - 4) + suffix + ".png"));
		if (resource.isEmpty()) return 0;
		try (var stream = resource.get().open(); NativeImage img = NativeImage.read(stream)) {
			int w = img.getWidth(), h = img.getHeight();
			if ((long) w * h > 16L * 1024 * 1024) return 0;
			int[] pixels = img.getPixelsABGR();
			// labPBR: an emission of 255 means none
			if (suffix.equals("_s")) for (int i = 0; i < pixels.length; i++) if ((pixels[i] >>> 24) == 255) pixels[i] &= 0x00ffffff;
			// few mips: a mob's texture is a tight layout of parts that would bleed into each other
			int mips = suffix.equals("_e") ? 1 : Math.clamp(32 - Integer.numberOfLeadingZeros(Math.min(w, h)), 1, 3);
			var sprite = new ShadePbr.Sprite(id, 0, 0, 0, w, h);
			long tex = ShadePbr.upload(new ShadePbr.Atlas(w, h, mips, List.of(sprite)),
				List.of(new ShadePbr.Material(sprite, pixels)), suffix.equals("_n"), Map.of());
			OWNED.add(tex);
			return tex;
		}
	}
}
