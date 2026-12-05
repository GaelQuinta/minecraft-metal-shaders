/*
 * Copyright 2026 mcopt-shade contributors
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */
package mcopt.metal.shade;

import com.mojang.blaze3d.platform.NativeImage;
import java.io.IOException;
import java.io.InputStream;
import net.minecraft.client.Minecraft;
import net.minecraft.client.renderer.texture.TextureAtlasSprite;
import net.minecraft.data.AtlasIds;
import net.minecraft.resources.Identifier;

/**
 * (pack moon) Minecraft's own moon while the player keeps it (mcopt.shade.moon=false: a resource pack's moon under the
 * shader's stars): how wide its disc is, so the sky hides the stars and the Milky Way behind it (shade_m2.metal
 * shadeSkyRadiance2 through ShadeLook.sunGeom.z). The texture says nothing about its dark side (a crescent's is as black as
 * the sprite's background), so the disc is measured on the full moon's sprite, once per stitched atlas (a resource reload
 * stitches new sprites). Render thread only.
 */
final class PackMoon {
	/** SkyRenderer.renderMoon: the quad's half side over its distance. */
	private static final float QUAD = 20f / 100f;
	/** Minecraft's own moon: 8 of its sprite's 32 texels. Also the answer while the texture can't be read. */
	private static final float VANILLA = 0.25f;
	/** A texel belongs to the disc from this share of the brightest one: a soft glow around the disc stays out. */
	private static final float DISC = 0.25f;

	private static TextureAtlasSprite measured;
	/** The disc's radius over the quad's half side. */
	private static float share = VANILLA;

	private PackMoon() {
	}

	/** The kept moon's angular radius (rad) with its quad at this size (user.moonSize). */
	static float discRadius(float size) {
		try {
			TextureAtlasSprite sprite = Minecraft.getInstance().getAtlasManager().getAtlasOrThrow(AtlasIds.CELESTIALS)
				.getSprite(Identifier.withDefaultNamespace("moon/full_moon"));
			if (sprite != measured) {
				measured = sprite;
				share = measure();
			}
		} catch (RuntimeException | LinkageError e) {
			// no atlas yet (or no game at all: the offline tools): the last answer
		}
		return (float) Math.atan(share * QUAD * size);
	}

	/**
	 * The full moon's disc as the circle with the area of its bright texels (a square moon gets the circle of its area), over
	 * the quad's half side. An animated sprite counts its first frame; a large texture is read every few texels.
	 */
	private static float measure() {
		var res = Minecraft.getInstance().getResourceManager().getResource(Identifier.withDefaultNamespace("textures/environment/celestial/moon/full_moon.png"));
		if (res.isEmpty()) return VANILLA;
		try (InputStream in = res.get().open(); NativeImage img = NativeImage.read(in)) {
			int w = img.getWidth(), h = Math.min(img.getHeight(), w), step = Math.max(w / 256, 1);
			float max = 0f;
			for (int y = 0; y < h; y += step) for (int x = 0; x < w; x += step) max = Math.max(max, brightness(img.getPixel(x, y)));
			if (!(max > 0f)) return VANILLA;
			int disc = 0, all = 0;
			for (int y = 0; y < h; y += step) {
				for (int x = 0; x < w; x += step) {
					all++;
					if (brightness(img.getPixel(x, y)) >= DISC * max) disc++;
				}
			}
			// the sprite covers the quad, 2 x 2 half sides: disc / all = pi r^2 / 4
			float r = 2f * (float) Math.sqrt(disc / (Math.PI * all));
			return Math.max(0.05f, Math.min(r, 1f));
		} catch (IOException | RuntimeException e) {
			return VANILLA;
		}
	}

	/** Luma x alpha of an ARGB texel, 0..1. */
	private static float brightness(int argb) {
		return (0.2126f * (argb >> 16 & 255) + 0.7152f * (argb >> 8 & 255) + 0.0722f * (argb & 255)) * (argb >>> 24) / (255f * 255f);
	}
}
