// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.shade;

import java.util.HashMap;
import java.util.HashSet;
import java.util.Map;
import java.util.Set;
import net.minecraft.resources.Identifier;

/**
 * Path-traced GI's CPU-side copies of a labPBR pack's emission and conductor channels (world-space light transport reads
 * them per sprite). Built from ShadePbr's specular sprites when a traced scene asks for them, dropped with it; ShadePbr
 * itself only hands out the pixels.
 */
final class ShadeGiPbr {
	private record Spec(Identifier name, int w, int h, int[] pixels) {}
	private static final Map<Identifier, byte[]> emissionMasks = new HashMap<>();
	private static final Map<Identifier, short[]> conductorMaps = new HashMap<>();
	// Sprites the pack gives a specular map: its data overrides the built-in surface defaults (ShadeGiSurfaces).
	private static final Set<Identifier> specularMaps = new HashSet<>();
	private static int materialRevision;
	/** ShadePbr.specularSource() the maps were built from; null: none. */
	private static Object prepared;

	private ShadeGiPbr() {
	}

	static short[] conductorMap(Identifier sprite) { return conductorMaps.get(sprite); }
	static boolean hasConductors() { return !conductorMaps.isEmpty(); }
	static boolean hasSpecularMaps() { return !specularMaps.isEmpty(); }
	static boolean specularMap(Identifier sprite) { return specularMaps.contains(sprite); }
	static byte[] emissionMask(Identifier sprite) { return emissionMasks.get(sprite); }
	static int materialRevision() { return materialRevision; }
	/** Another input of the materials changed (the built-in emission masks' switch, ShadeGiEmission): rebuild them. */
	static void changed() { materialRevision++; }

	// Preserve the decoded emission channel for world-space light transport. Most sprites
	// have no emissive texels, so they cost nothing after uploading their raster atlas.
	private static void retainEmitterMask(Spec material) {
		retainConductors(material);
		boolean emissive = false;
		for (int pixel : material.pixels) if ((pixel >>> 24) != 0) { emissive = true; break; }
		if (!emissive) return;
		Spec sprite = material;
		int w = Math.min(sprite.w, 64), h = Math.min(sprite.h, 64);
		byte[] mask = new byte[w*h];
		for (int y = 0; y < h; y++) for (int x = 0; x < w; x++) {
			int sum = 0, samples = 0;
			for (int sy = y*sprite.h/h; sy < (y+1)*sprite.h/h; sy++)
				for (int sx = x*sprite.w/w; sx < (x+1)*sprite.w/w; sx++) {
					sum += material.pixels[sy*sprite.w + sx] >>> 24;
					samples++;
				}
			mask[y*w + x] = (byte)((sum + samples/2)/samples);
		}
		emissionMasks.put(sprite.name, mask);
	}
	// labPBR G >= 230 identifies a conductor. Preserve both its coverage and
	// its smoothness when the transport texture downsamples a large pack.
	private static void retainConductors(Spec material) {
		boolean present = false;
		for (int pixel : material.pixels) if (((pixel >>> 8) & 255) >= 230) { present = true; break; }
		if (!present) return;
		Spec s = material;
		int w = Math.min(s.w, 64), h = Math.min(s.h, 64);
		short[] record = new short[w*h];
		for (int y=0; y<h; y++) for (int x=0; x<w; x++) {
			int smooth=0, metal=0, count=0;
			boolean perfectlySmooth=true;
			for (int sy=y*s.h/h; sy<(y+1)*s.h/h; sy++) {
				for (int sx=x*s.w/w; sx<(x+1)*s.w/w; sx++) {
					int pixel = material.pixels[sy*s.w+sx];
					if (((pixel >>> 8)&255) >= 230) {
						int value=pixel&255;
						smooth+=value;
						perfectlySmooth &= value==255;
						metal++;
					}
					count++;
				}
			}
			if (metal > 0) {
				int average=perfectlySmooth ? 255 : Math.min(254,(smooth+metal/2)/metal);
				record[y*w+x]=(short)(((255*metal+count/2)/count << 8) | average);
			}
		}
		conductorMaps.put(s.name, record);
	}
	// Build the transport-only CPU maps when a supported GI scene requests them. A late
	// K toggle or resource reload reads the current pack without re-uploading the raster atlas.
	static void prepare() {
		Object source = ShadePbr.specularSource();
		if (source == null) {
			clear();
			return;
		}
		if (source == prepared) return;
		conductorMaps.clear();
		emissionMasks.clear();
		specularMaps.clear();
		prepared = source;
		ShadePbr.specularSprites((name, w, h, pixels) -> {
			specularMaps.add(name);
			retainEmitterMask(new Spec(name, w, h, pixels));
		});
		materialRevision++;
	}

	static void clear() {
		if (prepared == null) return;
		prepared = null;
		conductorMaps.clear();
		emissionMasks.clear();
		specularMaps.clear();
		materialRevision++;
	}
}
