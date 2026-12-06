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
package mcopt.metal.shade.fog;

import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import mcopt.metal.shade.ShadeFrame;

/**
 * The per-frame state of the cloudlike fog, in the exact layout of struct FogParams (fog.metal; change both together).
 * 11 x float4 = 176 bytes.
 *
 * <p>The density is clouds.metal's cumulus function and the light is its scattering model, so the numbers come from the same
 * places: the sun's graded colour and the sky's ambient are ShadeFrame's (ShadeLook already graded them), and the phase and
 * multiple-scattering constants are the cloud layer's.
 */
public final class FogParams {
	/** Bytes of struct FogParams (fog.metal). */
	public static final int SIZE = 176;

	// The cloud module's scattering constants (CloudParams defaults, clouds.metal cloudSampleLight / cloudPhase).
	private static final float PHASE_G = 0.6f;      // the forward lobe's g
	private static final float SILVER = 0.4f;       // the narrow silver-lining lobe's weight
	private static final float BACK = 0.3f;         // the backward lobe's weight

	private FogParams() {
	}

	/**
	 * Packs one frame.
	 *
	 * @param out       the buffer, position 0, SIZE bytes
	 * @param f         the frame (its sun / moon colour and ambient are already graded by ShadeLook)
	 * @param sigma     extinction at density 1, 1/block
	 * @param dist      the march's end, blocks
	 * @param floorY    the band's floor, absolute y
	 * @param lid       the band's height above the floor, blocks
	 * @param near      where the march starts, blocks from the eye
	 * @param edgeExp   the density edges' exponent (higher = crisper tops)
	 * @param weatherK  the weather map's frequency multiplier (the banks' size: 8 turns ~250-block cells into ~31-block ones)
	 * @param billowK   the 3D noise's frequency multiplier
	 * @param erosion   the billows' erosion depth (the wisps' depth at the crowns)
	 * @param coverage  the regional coverage (how much of the map holds a bank)
	 * @param type      the cloud type: 0 = a flat deck (fog banks), 1 = towering (the tallest cores)
	 * @param detailK   the fine layer's frequency multiplier
	 * @param detailErosion the fine layer's erosion depth
	 * @param clock     the banks' drift clock (s)
	 * @param exposure  the pre-exposure scale the in-scatter is added at
	 * @param hist      the temporal history's weight (0 disables the history)
	 * @param drop      ignore the history this frame
	 * @param frame     the frame counter
	 * @param jitter    the march's per-frame offset in [0, 1)
	 * @param daylightMin the sky light the air needs for full density (0 = ignore light); below it the medium fades out
	 * @param valleyRadius how far the valley test looks, blocks
	 * @param motes     the motes' emission strength (0 = off): the fog march's blue points of light, attenuated by the fog
	 *                  itself rather than added to the finished image (fog.metal fogMoteGlow)
	 */
	public static void pack(ByteBuffer out, int fogW, int fogH, int liveW, int liveH, ShadeFrame f, float sigma, float dist, float floorY,
		float lid, float near, float edgeExp, float weatherK, float billowK, float erosion, float coverage, float type, float detailK,
		float detailErosion, float clock, float exposure, float hist, boolean drop, int frame, float jitter,
		float daylightMin, float valleyRadius, float motes) {
		ByteBuffer b = out.duplicate().order(ByteOrder.LITTLE_ENDIAN);
		put4(b, 0, fogW, fogH, liveW, liveH);
		// shape.w: the strength. Always 1: the caller does not encode a pass at all when the fog is off.
		put4(b, 16, sigma, dist, FogConfig.steps(), 1f);
		put4(b, 32, floorY, lid, near, edgeExp);
		put4(b, 48, weatherK, billowK, erosion, coverage);
		// the light: ShadeLook has graded f.sky.light already, so this is the same sun the terrain is lit by. w: the sky's
		// share of the ambient.
		float[] l = f.sky.light;
		put4(b, 64, l[0], l[1], l[2], 1f);
		// the sky's ambient colour and the ground's share of it: what keeps the medium's belly blue-grey instead of black
		float[] amb = f.sky.ambientSky;
		float sunLuma = 0.2126f * l[0] + 0.7152f * l[1] + 0.0722f * l[2];
		put4(b, 80, amb[0], amb[1], amb[2], Math.min(0.35f, 0.2f + 0.15f * sunLuma));
		// phase.w is the cloud type: it drives the vertical profile's height and how far the footprint shrinks with height
		put4(b, 96, PHASE_G, SILVER, BACK, type);
		// w: the daylight the air needs to hold a bank (0 = ignore light). The march fades the medium out below it, which is
		// what keeps fog out of caves: a cave's ground is under a roof, so the sky light there is ~0.
		put4(b, 112, 0.5f, 0.5f, 0.5f, daylightMin);
		float[] dir = f.sky.lightDir;
		put4(b, 128, dir[0], dir[1], dir[2], exposure);
		// z: the valley test's radius. Wide enough to see the surrounding ridge rather than the same block face.
		put4(b, 144, hist, drop ? 1f : 0f, valleyRadius, jitter);
		// y: the motes (fog.metal fogMoteGlow). 0 unless the Fantasy style has them on: the march then skips the test entirely.
		put4(b, 160, detailK, motes, detailErosion, clock);
	}

	private static void put4(ByteBuffer b, int at, float x, float y, float z, float w) {
		b.putFloat(at, x).putFloat(at + 4, y).putFloat(at + 8, z).putFloat(at + 12, w);
	}
}
