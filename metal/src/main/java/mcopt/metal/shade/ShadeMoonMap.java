/* Copyright 2026 mcopt-shade contributors.
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy at https://www.apache.org/licenses/LICENSE-2.0
 * Unless required by applicable law or agreed to in writing, software distributed
 * under the License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES OR
 * CONDITIONS OF ANY KIND, either express or implied. See the License for details.
 */
package mcopt.metal.shade;

import java.awt.image.BufferedImage;
import java.io.InputStream;
import java.nio.ByteBuffer;
import java.nio.file.Files;
import java.nio.file.Path;
import javax.imageio.ImageIO;
import org.lwjgl.system.MemoryUtil;

/**
 * (real moon map) The moon's real surface from NASA's LRO data, when it is installed. tools/moon/make_moon_map.py turns NASA's
 * CGI Moon Kit (the LROC colour map and the LOLA height map: public NASA data, credit NASA's Scientific Visualization Studio)
 * into two S x S PNG atlases (moon_albedo.png, moon_normal.png: the equirectangular map on top, its mip chain below), and this
 * class uploads them once and binds them as the sky pass's fragment textures 40 and 41 (sky.fs.metal moonAlbedo / moonNormal).
 * shadeMoonDisc reads them (shade_m2.metal lunarAtlas) in place of its procedural surface; ShadeLook.celestial[1].w carries S (0 = no map,
 * the procedural moon). No image ships in this repository: the PNGs are looked up in &lt;game dir&gt;/config/mcopt-metal/moon/
 * first (no rebuild needed) and then in the jar under assets/mcopt-metal/shade/moon/. Render thread only.
 */
public final class ShadeMoonMap {
	private ShadeMoonMap() {
	}

	private static final int ALBEDO = 0, NORMAL = 1;
	static final String KEY = "mcopt.shade.moonMap";
	private static final String[] FILES = {"moon_albedo.png", "moon_normal.png"};
	private static boolean attempted, ready;
	private static int size;

	/** The atlas size S when the maps are loaded and wanted, else 0. */
	public static float size() {
		return ready ? size : 0f;
	}

	/** Every frame (cheap): loads the maps once when wanted and installed; lets them go when switched off. */
	public static void ensure() {
		boolean want = Live.b(KEY, false) && ShadeLook.ownMoon(); // opt-in
		if (!want) {
			if (ready) {
				ShadeNative.moonMap(ALBEDO, 0);
				ShadeNative.moonMap(NORMAL, 0);
				ready = false;
				size = 0;
			}
			attempted = false;
			return;
		}
		if (ready || attempted || ShadeBindings.ctx() == 0) return;
		attempted = true;
		try {
			BufferedImage a = read(FILES[0]), n = read(FILES[1]);
			if (a == null || n == null) return; // not installed: the procedural moon
			int s = a.getWidth();
			if (a.getHeight() != s || n.getWidth() != s || n.getHeight() != s || s < 256 || s > 8192 || Integer.bitCount(s) != 1) {
				System.out.println("[mcopt] shade: moon map ignored: the two atlases must be the same square power-of-two size (256..8192), got "
					+ a.getWidth() + "x" + a.getHeight() + " and " + n.getWidth() + "x" + n.getHeight());
				return;
			}
			upload(a, ALBEDO, "mcopt shade: moon albedo");
			upload(n, NORMAL, "mcopt shade: moon normal");
			size = s;
			ready = true;
			System.out.println("[mcopt] shade: real moon map loaded (" + s + "x" + s + " atlases)");
		} catch (Throwable e) {
			System.out.println("[mcopt] shade: real moon map unavailable, procedural moon: " + e);
			ShadeNative.moonMap(ALBEDO, 0);
			ShadeNative.moonMap(NORMAL, 0);
		}
	}

	private static void upload(BufferedImage img, int slot, String label) {
		int w = img.getWidth(), h = img.getHeight();
		int[] px = img.getRGB(0, 0, w, h, null, 0, w);
		ByteBuffer buf = MemoryUtil.memAlloc(w * h * 4);
		long tex = 0;
		try {
			for (int i = 0; i < px.length; i++) {
				int p = px[i];
				buf.put(i * 4, (byte) (p >> 16)).put(i * 4 + 1, (byte) (p >> 8)).put(i * 4 + 2, (byte) p).put(i * 4 + 3, (byte) (p >>> 24));
			}
			tex = ShadeRender.textureCpu(w, h, label);
			ShadeRender.upload(tex, 0, 0, w, h, MemoryUtil.memAddress(buf), w * 4);
			ShadeNative.moonMap(slot, tex);
		} finally {
			MemoryUtil.memFree(buf);
			if (tex != 0) ShadeNative.textureRelease(tex); // the native side keeps its own reference while it binds the texture
		}
	}

	private static BufferedImage read(String name) throws Exception {
		Path p = net.fabricmc.loader.api.FabricLoader.getInstance().getGameDir().resolve("config").resolve("mcopt-metal").resolve("moon").resolve(name);
		if (Files.isRegularFile(p)) {
			try (InputStream in = Files.newInputStream(p)) {
				return ImageIO.read(in);
			}
		}
		try (InputStream in = ShadeMoonMap.class.getResourceAsStream("/assets/mcopt-metal/shade/moon/" + name)) {
			return in == null ? null : ImageIO.read(in);
		}
	}
}
