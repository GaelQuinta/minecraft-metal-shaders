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

/**
 * The sky's fill as the path tracer takes it (GiPixelParams.sky) under the preview mcopt.shade.ptgi.test.skyBlend. The sky
 * stops adding the sun's scattering once the sun is 0.22 below the horizon (ShadeSky.radiance); on screen that ends the
 * afterglow, and the author's sky is left as it is. The fill the trace takes from it stepped there by 6 to 14% in one frame,
 * which the trace's history follows as a jump. Within HALF of the cut the trace instead takes the author's fill with and
 * without the sun's scattering (ShadeSky's own radiance and ambient quadrature, the cut set either way) mixed by a
 * smoothstep centred on it, so it fades through the cut and equals the author's value everywhere else, bit for bit.
 * Pure math, render thread only (shared scratch). Public for the fixture's Weather.java, which compiles it with ShadeSky.
 */
public final class ShadeGiSky {
	public static final float CUT = -0.22f, HALF = 0.015f;
	private static final float[] WITH = new float[3], WITHOUT = new float[3], SAMPLE = new float[3];

	private ShadeGiSky() {
	}

	/** The traced fill into out: author (ShadeSky.Result.ambientSky for s) away from the cut, the blend within HALF of it. */
	public static void fill(ShadeSky.Sky s, float[] author, float[] out) {
		float y = s.sunY();
		if (!(Math.abs(y - CUT) < HALF)) {
			System.arraycopy(author, 0, out, 0, 3);
			return;
		}
		ambient(s, true, WITH);
		ambient(s, false, WITHOUT);
		float m = ShadeSky.smoothstep(CUT - HALF, CUT + HALF, y);
		for (int k = 0; k < 3; k++) out[k] = WITHOUT[k] + (WITH[k] - WITHOUT[k]) * m;
	}

	/** ShadeSky.compute's sky fill on an upward face, with the sun's scattering in or out. */
	static void ambient(ShadeSky.Sky s, boolean sun, float[] out) {
		out[0] = out[1] = out[2] = 0f;
		for (float[] sample : ShadeSky.AMBIENT_SAMPLES) {
			ShadeSky.radiance(s, sample[0], sample[1], sample[2], SAMPLE, sun);
			for (int k = 0; k < 3; k++) out[k] += SAMPLE[k] * sample[1] * sample[3];
		}
		float k1 = ShadeSky.AMBIENT_BOOST / ShadeSky.SKY_BRIGHTNESS / (float) Math.PI;
		for (int k = 0; k < 3; k++) out[k] *= k1;
		ShadeSky.desaturate(out, ShadeSky.AMBIENT_DESATURATE);
	}
}
