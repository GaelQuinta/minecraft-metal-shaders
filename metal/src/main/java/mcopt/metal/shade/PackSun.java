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
 * Minecraft's own sun while the player keeps it (mcopt.shade.sun=false: a resource pack's sun): the size, the shape and the
 * colour of its bright body, so the water seen from below shows the sun the sky draws (water.metal shadeWaterKeptSun, through
 * ShadeLook.sunGeom.x). The texture isn't bound in the water, so the body is measured on the sprite, once per stitched atlas
 * (a resource reload stitches new sprites). Render thread only.
 */
final class PackSun {
	/** A texel belongs to the body from this share of the brightest one, both the strongest linear channel: the glow around it stays out. */
	private static final float BODY = 0.25f;
	/** Where the corners are looked for, over the half side of the square with the body's area: a disc of that area is empty there. */
	private static final float CORNER = 0.85f;
	/** Minecraft's own sun: a pale yellow square, 8 of its sprite's 32 texels. Also the answer while the texture can't be read. */
	private static final Body VANILLA = new Body(0.25f, false, 1f, 0.8f, 0.37f);
	/** A pack that hides the sun: a blank texture. */
	private static final Body NONE = new Body(0f, false, 0f, 0f, 0f);

	/** The half side (square) or radius (round) over the quad's half side, and the mean linear colour. */
	private record Body(float extent, boolean round, float r, float g, float b) {
	}

	private static TextureAtlasSprite measured;
	private static Body body = VANILLA;

	private PackSun() {
	}

	/**
	 * The kept sun for the shader, below 2^24, so a float holds it exactly: bits 0-7 the body's extent, 8 round, 9-23 its colour,
	 * five bits a channel, square-rooted. The game fades its sun out with the rain level (SkyRenderer), so the colour does too.
	 */
	static int packed(float rain) {
		try {
			TextureAtlasSprite sprite = Minecraft.getInstance().getAtlasManager().getAtlasOrThrow(AtlasIds.CELESTIALS)
				.getSprite(Identifier.withDefaultNamespace("sun"));
			if (sprite != measured) {
				measured = sprite;
				body = measure();
			}
		} catch (RuntimeException | LinkageError e) {
			// no atlas yet (or no game at all: the offline tools): the last answer
		}
		Body s = body;
		float k = 1f - rain;
		return Math.round(Math.clamp(s.extent, 0f, 1f) * 255f) | (s.round ? 1 << 8 : 0) | channel(s.r * k) << 9 | channel(s.g * k) << 14 | channel(s.b * k) << 19;
	}

	private static int channel(float linear) {
		return Math.round((float) Math.sqrt(Math.clamp(linear, 0f, 1f)) * 31f);
	}

	/** An animated sprite counts its first frame; a large texture is read every few texels. */
	private static Body measure() {
		var res = Minecraft.getInstance().getResourceManager().getResource(Identifier.withDefaultNamespace("textures/environment/celestial/sun.png"));
		if (res.isEmpty()) return VANILLA;
		try (InputStream in = res.get().open(); NativeImage img = NativeImage.read(in)) {
			int w = img.getWidth(), h = Math.min(img.getHeight(), w), step = Math.max(w / 256, 1);
			float max = 0f;
			for (int y = 0; y < h; y += step) for (int x = 0; x < w; x += step) max = Math.max(max, light(img.getPixel(x, y)));
			if (!(max > 0f)) return NONE;
			float r = 0f, g = 0f, b = 0f;
			int lit = 0, all = 0;
			for (int y = 0; y < h; y += step) {
				for (int x = 0; x < w; x += step) {
					all++;
					int c = img.getPixel(x, y);
					if (light(c) < BODY * max) continue;
					lit++;
					float a = (c >>> 24) / 255f;
					r += a * linear(c >> 16);
					g += a * linear(c >> 8);
					b += a * linear(c);
				}
			}
			// the sprite covers the quad, 2 x 2 half sides: lit / all = side^2 (square) = pi r^2 / 4 (round)
			float side = (float) Math.sqrt((double) lit / all);
			int corners = 0;
			for (int k = 0; k < 4; k++) {
				float u = 0.5f + (k & 1) * CORNER * side - 0.5f * CORNER * side, v = 0.5f + (k >> 1) * CORNER * side - 0.5f * CORNER * side;
				if (light(img.getPixel(Math.min((int) (u * w), w - 1), Math.min((int) (v * h), h - 1))) >= BODY * max) corners++;
			}
			boolean round = corners < 3;
			return new Body(round ? side * (float) (2.0 / Math.sqrt(Math.PI)) : side, round, r / lit, g / lit, b / lit);
		} catch (IOException | RuntimeException e) {
			return VANILLA;
		}
	}

	/** A display value 0..255 (the low byte) as celestial.fs.metal linearizes it. */
	private static float linear(int c) {
		return (float) Math.pow((c & 255) / 255f, 2.2);
	}

	/** The strongest channel of an ARGB texel as the sky draws it (additive, times its alpha), 0..1: a deep red or blue counts like a white. */
	private static float light(int argb) {
		return Math.max(linear(argb >> 16), Math.max(linear(argb >> 8), linear(argb))) * (argb >>> 24) / 255f;
	}
}
