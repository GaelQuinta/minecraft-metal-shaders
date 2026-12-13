// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.shade;

import java.nio.*;
import java.util.*;
import mcopt.metal.mixin.ptgi.GiSpriteAccess;
import net.minecraft.client.model.geom.builders.UVPair;
import net.minecraft.client.renderer.texture.TextureAtlasSprite;
import net.minecraft.client.resources.model.geometry.BakedQuad;
import org.lwjgl.system.MemoryUtil;

/** Append-only material IDs keep cached sections and in-flight snapshots valid across reloads. */
final class ShadeGiTextures {
	static final int LIMIT = 16384, PIXELS = 4194304, STRIDE = 64;
	static final int FACE_METADATA_WORDS = 2;
	// builtin: the emission mask is ShadeGiEmission's, not a pack's (the cell then takes emission code 3).
	private record Texture(int offset, int width, int height, int mask, int distribution, int conductor, float[] emission, boolean builtin, float maskMean) {}
	private static final Map<TextureAtlasSprite, Texture> textures = new IdentityHashMap<>();
	// A tinted model quad's texture (ShadeGiArchitecture, realModels): the sprite's texels times its tint colour, once per colour.
	private record TintKey(TextureAtlasSprite sprite, int tint) {}
	private static final Map<TintKey, Texture> tintedTextures = new HashMap<>();
	// A face of one colour (ShadeGiEntityModels: a block-entity model's face, its entity texture's mean): one texel each.
	private static final Map<Integer, Texture> flatTextures = new HashMap<>();
	private record MaterialKey(Texture texture, List<Float> mapping, List<Float> mean) {}
	private static final Map<MaterialKey, Integer> mappings = new HashMap<>();
	private static ByteBuffer materials, pixels;
	private static int count, used;
	private static boolean warned;
	static void clear() {
		textures.clear();
		tintedTextures.clear();
		flatTextures.clear();
		mappings.clear();
		count = used = 0;
		warned = false;
		if (materials != null) {
			MemoryUtil.memFree(materials);
			materials = null;
		}
		if (pixels != null) {
			MemoryUtil.memFree(pixels);
			pixels = null;
		}
	}
	static int count() {
		return count;
	}
	static int pixels() {
		return used;
	}
	static float[] emission(TextureAtlasSprite sprite) {
		Texture texture = textures.get(sprite);
		return texture == null ? null : texture.emission;
	}
	static boolean builtinEmission(TextureAtlasSprite sprite) {
		Texture texture = textures.get(sprite);
		return texture != null && texture.builtin && texture.emission != null;
	}
	/** The mean of a sprite's emission mask (0 to 1), 0 without one. */
	static float maskMean(TextureAtlasSprite sprite) {
		Texture texture = textures.get(sprite);
		return texture == null ? 0 : texture.maskMean;
	}
	static long materialsAddress() {
		return materials == null ? 0 : MemoryUtil.memAddress(materials);
	}
	static long pixelsAddress() {
		return pixels == null ? 0 : MemoryUtil.memAddress(pixels);
	}
	// Validate a complete cube face. Partial/procedural/multi-quad faces retain averages.
	static float[][] mapping(BakedQuad q) {
		if (q == null)
			return null;
		return mapping(q, true);
	}
	static float[][] mapping(BakedQuad q, boolean cube) {
		var normal = q.direction().getUnitVec3f();
		int axis = Math.abs(normal.x()) > .5 ? 0 : Math.abs(normal.y()) > .5 ? 1 : 2;
		int a = (axis + 1) % 3, b = (axis + 2) % 3;
		float plane = q.position0().get(axis);
		if (cube && Math.abs(plane - (normal.get(axis) > 0 ? 1 : 0)) > .00001f) return null;
		float minU = 1, minV = 1, maxU = 0, maxV = 0;
		for (int k = 0; k < 4; k++) {
			var v = q.position(k);
			if (Math.abs(v.get(axis) - plane) > .00001f) return null;
			minU = Math.min(minU, v.get(a)); maxU = Math.max(maxU, v.get(a));
			minV = Math.min(minV, v.get(b)); maxV = Math.max(maxV, v.get(b));
		}
		if (maxU - minU <= .00001f || maxV - minV <= .00001f) return null;
		if (cube && (Math.abs(minU) + Math.abs(minV) + Math.abs(1-maxU) + Math.abs(1-maxV) > .00001f)) return null;
		int corners = 0;
		for (int k = 0; k < 4; k++) {
			var v = q.position(k);
			if (Math.min(Math.abs(v.get(a) - minU), Math.abs(v.get(a) - maxU)) > .00001f ||
				Math.min(Math.abs(v.get(b) - minV), Math.abs(v.get(b) - maxV)) > .00001f) return null;
			corners |= 1 << ((v.get(a) > (minU+maxU)*.5f ? 1 : 0) + (v.get(b) > (minV+maxV)*.5f ? 2 : 0));
		}
		if (corners != 15) return null;
		return affineMapping(q);
	}
	static float[][] affineMapping(BakedQuad q) {
		var p = q.position0();
		var e1 = new org.joml.Vector3f(q.position1()).sub(p);
		var e2 = new org.joml.Vector3f(q.position3()).sub(p);
		if (Math.abs(e1.dot(e2)) > .00001f) return null;
		e1.div(e1.lengthSquared());
		e2.div(e2.lengthSquared());
		var sprite = q.materialInfo().sprite();
		float[][] out = new float[2][4];
		for (int dim = 0; dim < 2; dim++) {
			float lo = dim == 0 ? sprite.getU0() : sprite.getV0(), span = (dim == 0 ? sprite.getU1() : sprite.getV1()) - lo;
			if (span <= 0)
				return null;
			float v0 = (uv(q, 0, dim) - lo) / span, d1 = (uv(q, 1, dim) - uv(q, 0, dim)) / span, d2 = (uv(q, 3, dim) - uv(q, 0, dim)) / span;
			for (int k = 0; k < 3; k++) out[dim][k] = e1.get(k) * d1 + e2.get(k) * d2;
			out[dim][3] = v0 - out[dim][0] * p.x() - out[dim][1] * p.y() - out[dim][2] * p.z();
			for (int k = 0; k < 4; k++) {
				var v = q.position(k);
				float actual = out[dim][0] * v.x() + out[dim][1] * v.y() + out[dim][2] * v.z() + out[dim][3];
				if (!Float.isFinite(actual) || Math.abs(actual - (uv(q, k, dim) - lo) / span) > .0001)
					return null;
			}
		}
		return out;
	}
	private static float uv(BakedQuad q, int k, int dim) {
		long uv = q.packedUV(k);  // through the game's own unpacking: the halves' order is the game's to choose
		return dim == 0 ? UVPair.unpackU(uv) : UVPair.unpackV(uv);
	}
	static int register(BakedQuad q, float[] mean) {
		return register(q, mean, mapping(q));
	}
	static int register(BakedQuad q, float[] mean, float[][] mapping) {
		return register(q, mean, mapping, -1);
	}
	/**
	 * tint: the quad's tint colour (0xRRGGBB, as the raster multiplies its texels by it), or -1 for none. A tinted quad's
	 * texels are stored multiplied by it and its mean with it, so its traced albedo is the tinted colour the raster draws.
	 */
	static int register(BakedQuad q, float[] mean, float[][] mapping, int tint) {
		if (mapping == null)
			return 1;
		var sprite = q.materialInfo().sprite();
		Texture t = textures.computeIfAbsent(sprite, ShadeGiTextures::load);
		if (t.width == 0)
			return 1;
		if (tint >= 0) {
			Texture base = t;
			t = tintedTextures.computeIfAbsent(new TintKey(sprite, tint), k -> tinted(base, tint));
			if (t.width == 0)
				return 1;
			mean = new float[] {mean[0] * linear(tint >> 16 & 255), mean[1] * linear(tint >> 8 & 255), mean[2] * linear(tint & 255)};
		}
		List<Float> uv = new ArrayList<>(8);
		for (float[] axis : mapping)
			for (float v : axis) uv.add(v);
		MaterialKey key = new MaterialKey(t, List.copyOf(uv), List.of(mean[0], mean[1], mean[2]));
		Integer previous = mappings.get(key);
		if (previous != null)
			return previous;
		if (count >= LIMIT) {
			limit();
			return 1;
		}
		if (materials == null)
			materials = MemoryUtil.memAlloc(LIMIT * STRIDE).order(ByteOrder.LITTLE_ENDIAN);
		int off = count * STRIDE;
		for (int dim = 0; dim < 2; dim++)
			for (int k = 0; k < 4; k++) materials.putFloat(off + dim * 16 + k * 4, mapping[dim][k]);
		for (int k = 0; k < 4; k++) materials.putFloat(off + 32 + k * 4, k < 3 ? mean[k] : 0);
		int distribution = t.distribution != 0 && coversWholeSprite(mapping, q.direction().getAxis().ordinal()) ? t.distribution : 0;
		if ((distribution != 0 || t.conductor != 0) && used+FACE_METADATA_WORDS <= PIXELS) {
			// Optional per-face metadata. Each uint offset is 1-based, zero indicates absence.
			materials.putFloat(off + 44, used+1);
			pixels.putInt(4*used++, distribution);
			pixels.putInt(4*used++, t.conductor);
		}
		materials.putInt(off + 48, t.offset).putInt(off + 52, t.width).putInt(off + 56, t.height).putInt(off + 60, t.mask);
		int id = (count++) + 2;
		mappings.put(key, id);
		return id; // 0/1 retain the legacy face-average ABI.
	}
	/**
	 * A material of one linear colour, mapped across a face's plane (mapping: its u and v gradients and offsets, which lie in
	 * the face, as giModelNormal reads them). Returns its id (2 and up), or 1 when a registry is full.
	 */
	static int registerFlat(float[] colour, float[][] mapping) {
		int srgb = 0xff000000;
		for (int k = 0; k < 3; k++) {
			float c = Math.clamp(colour[k], 0f, 1f);
			float e = c <= .0031308f ? c * 12.92f : 1.055f * (float) Math.pow(c, 1 / 2.4) - .055f;
			srgb |= Math.round(e * 255) << (16 - 8 * k);
		}
		final int packed = srgb;
		Texture t = flatTextures.computeIfAbsent(packed, k -> {
			if (used + 1 > PIXELS) {
				limit();
				return new Texture(0, 0, 0, 0, 0, 0, null, false, 0);
			}
			if (pixels == null)
				pixels = MemoryUtil.memAlloc(PIXELS * 4).order(ByteOrder.LITTLE_ENDIAN);
			pixels.putInt(4 * used, packed);
			return new Texture(used++, 1, 1, 0, 0, 0, null, false, 0);
		});
		if (t.width == 0)
			return 1;
		List<Float> uv = new ArrayList<>(8);
		for (float[] axis : mapping)
			for (float v : axis) uv.add(v);
		MaterialKey key = new MaterialKey(t, List.copyOf(uv), List.of(colour[0], colour[1], colour[2]));
		Integer previous = mappings.get(key);
		if (previous != null)
			return previous;
		if (count >= LIMIT) {
			limit();
			return 1;
		}
		if (materials == null)
			materials = MemoryUtil.memAlloc(LIMIT * STRIDE).order(ByteOrder.LITTLE_ENDIAN);
		int off = count * STRIDE;
		for (int dim = 0; dim < 2; dim++)
			for (int k = 0; k < 4; k++) materials.putFloat(off + dim * 16 + k * 4, mapping[dim][k]);
		for (int k = 0; k < 4; k++) materials.putFloat(off + 32 + k * 4, k < 3 ? colour[k] : 0);
		materials.putInt(off + 48, t.offset).putInt(off + 52, 1).putInt(off + 56, 1).putInt(off + 60, 0);
		int id = (count++) + 2;
		mappings.put(key, id);
		return id;
	}
	private static float linear(int c) {
		float s = c / 255f;
		return s <= .04045f ? s / 12.92f : (float) Math.pow((s + .055f) / 1.055f, 2.4);
	}
	private static Texture tinted(Texture base, int tint) {
		int n = base.width * base.height;
		if (used + n > PIXELS) {
			limit();
			return new Texture(0, 0, 0, 0, 0, 0, null, false, 0);
		}
		int start = used;
		for (int i = 0; i < n; i++) {
			int p = pixels.getInt(4 * (base.offset + i));
			int red = (p >> 16 & 255) * (tint >> 16 & 255) / 255, green = (p >> 8 & 255) * (tint >> 8 & 255) / 255, blue = (p & 255) * (tint & 255) / 255;
			pixels.putInt(4 * used++, (p & 0xff000000) | red << 16 | green << 8 | blue);
		}
		return new Texture(start, base.width, base.height, base.mask, base.distribution, base.conductor, base.emission, base.builtin, base.maskMean);
	}
	private static void limit() {
		if (!warned) {
			warned = true;
			System.err.println("[mcopt] GI texture cache limit reached; new materials use face averages.");
		}
	}
	private static Texture load(TextureAtlasSprite sprite) {
		var contents = sprite.contents();
		var image = ((GiSpriteAccess) contents).mcopt$giSourceImage();
		int srcW = contents.width(), srcH = contents.height(), w = Math.min(64, srcW), h = Math.min(64, srcH);
		if (used + w * h > PIXELS) {
			limit();
			return new Texture(0, 0, 0, 0, 0, 0, null, false, 0);
		}
		if (pixels == null)
			pixels = MemoryUtil.memAlloc(PIXELS * 4).order(ByteOrder.LITTLE_ENDIAN);
		int start = used;
		for (int y = 0; y < h; y++)
			for (int x = 0; x < w; x++) pixels.putInt(4 * used++, image.getPixel((2 * x + 1) * srcW / (2 * w), (2 * y + 1) * srcH / (2 * h)));
		int conductor = appendConductors(ShadeGiPbr.conductorMap(contents.name()),w*h);
		byte[] mask = ShadeGiPbr.emissionMask(contents.name());
		// Without a pack's emission map, a built-in mask (mcopt.shade.ptgi.test.materials) for vanilla light sources.
		boolean builtin = false;
		if (mask == null) {
			mask = ShadeGiEmission.mask(contents.name(), srcW, srcH, w, h, image::getPixel);
			builtin = mask != null;
		}
		if (mask == null || mask.length != w*h) return new Texture(start, w, h, 0, 0, conductor, null, false, 0);
		int words = (mask.length + 3)/4;
		if (used + words > PIXELS) {
			limit();
			return new Texture(start, w, h, 0, 0, conductor, null, false, 0);
		}
		int firstWord = used;
		for (int first = 0; first < mask.length; first += 4) {
			int word = 0;
			for (int b = 0; b < Math.min(4, mask.length-first); b++) word |= (mask[first+b] & 255) << (8*b);
			pixels.putInt(4*used++, word);
		}
		float maskSum = 0;
		for (byte b : mask) maskSum += (b & 255) / 255f;
		return new Texture(start, w, h, firstWord+1, emissionDistribution(start, w, h, mask), conductor, meanEmission(sprite, mask), builtin,
			maskSum / mask.length);
	}
	static float[] meanEmission(TextureAtlasSprite sprite) {
		return meanEmission(sprite, ShadeGiPbr.emissionMask(sprite.contents().name()));
	}
	private static float[] meanEmission(TextureAtlasSprite sprite, byte[] mask) {
		var contents = sprite.contents();
		if (mask == null) return null;
		int srcW=contents.width(), srcH=contents.height(), w=Math.min(64,srcW), h=Math.min(64,srcH);
		if (mask.length != w*h) return null;
		var image = ((GiSpriteAccess) contents).mcopt$giSourceImage();
		float[] emission = new float[3];
		for (int y=0; y<h; y++) for (int x=0; x<w; x++) {
			int color = image.getPixel((2*x+1)*srcW/(2*w),(2*y+1)*srcH/(2*h));
			float intensity = (mask[x+y*w]&255) / (255f * mask.length);
			for (int c=0; c<3; c++) emission[c] += intensity * ShadeGiMaterials.linear(color >> (16-c*8) & 255);
		}
		return emission;
	}
	// A full, possibly rotated/flipped square has an orthonormal UV transform and
	// maps its center to (.5,.5). Cropped or tiled faces keep uniform area sampling.
	private static boolean coversWholeSprite(float[][] mapping, int axis) {
		int a = (axis+1)%3, b = (axis+2)%3;
		for (float[] row : mapping) {
			float x = Math.abs(row[a]), y = Math.abs(row[b]);
			if (Math.abs(x+y-1) > .0001f || Math.min(x,y) > .0001f ||
				Math.abs(.5f*(row[a]+row[b])+row[3]-.5f) > .0001f) return false;
		}
		return Math.abs(mapping[0][a]*mapping[1][b]-mapping[0][b]*mapping[1][a]) > .9999f;
	}

	// Integrate the linear RGB magnitude over each eighth of the texture in both
	// axes, including partial texels for unusual image sizes. One table serves all
	// rotated/mirrored faces using the same sprite.
	private static int emissionDistribution(int base, int w, int h, byte[] mask) {
		final int tiles = 8, count = tiles*tiles;
		if (used + count > PIXELS) return 0;
		double[] mass = new double[count];
		double total = 0, largest = 0;
		for (int ty=0; ty<tiles; ty++) for (int tx=0; tx<tiles; tx++) {
			double x0 = tx*w/(double)tiles, x1 = (tx+1)*w/(double)tiles;
			double y0 = ty*h/(double)tiles, y1 = (ty+1)*h/(double)tiles;
			double value = 0;
			for (int y=(int)y0; y<Math.ceil(y1); y++) {
				double dy = Math.min(y1,y+1)-Math.max(y0,y);
				for (int x=(int)x0; x<Math.ceil(x1); x++) {
					int i = x+y*w, color = pixels.getInt(4*(base+i));
					float r = ShadeGiMaterials.linear((color>>16)&255), g = ShadeGiMaterials.linear((color>>8)&255);
					float b = ShadeGiMaterials.linear(color&255);
					double dx = Math.min(x1,x+1)-Math.max(x0,x);
					value += dx*dy*(mask[i]&255)*Math.sqrt(r*r+g*g+b*b);
				}
			}
			mass[tx+tiles*ty] = value;
			total += value;
			largest = Math.max(largest,value);
		}
		if (largest*count < total*1.25 || total <= 0) return 0;
		int offset = used;
		double cumulative = 0;
		for (int i=0; i<count; i++) {
			// Retain uniform support even with dark tints or a new material mapping.
			cumulative += (63.0/64)*mass[i]/total + 1.0/(64*count);
			pixels.putFloat(4*used++, i+1==count ? 1 : (float)cumulative);
		}
		return offset+1;
	}

	private static int appendConductors(short[] map, int size) {
		if (map == null || map.length != size) return 0;
		if (used+(size+1)/2 > PIXELS) { limit(); return 0; }
		int offset = used+1;
		for (int i=0; i<size; i+=2) {
			int word=map[i]&65535;
			if (i+1<size) word |= (map[i+1]&65535)<<16;
			pixels.putInt(4*used++,word);
		}
		return offset;
	}
	private ShadeGiTextures() {}
}
