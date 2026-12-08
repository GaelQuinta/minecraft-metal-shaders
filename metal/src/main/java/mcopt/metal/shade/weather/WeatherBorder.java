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
package mcopt.metal.shade.weather;

import java.util.Arrays;
import mcopt.metal.shade.Live;

/**
 * Issue #107: Smooth rain/snow curtain fade near dry-biome borders (desert, savanna, badlands).
 *
 * <p>Pure math (no Minecraft types) with reusable scratch grids (zero per-frame allocations).
 * When no dry cell lies within the weather radius + fade margin (the 99% common case), {@link #uniformFull} stays true
 * and {@link #fadeAt(int, int)} returns {@code 1f} in O(1) without running the distance transform.
 */
public final class WeatherBorder {
	private static final short INF = 10000;

	private static boolean uniformFull = true;
	private static int originX, originZ, side;
	private static byte[] cellState = new byte[0]; // 0 = unknown, 1 = wet, 2 = dry (NONE)
	private static short[] dist = new short[0];
	private static float[] fade = new float[0];

	private WeatherBorder() {
	}

	/** Live border fade width in blocks (mcopt.shade.weather.borderFade, default 6, 0 = vanilla hard wall). */
	public static float fadeWidth() {
		return Live.f("mcopt.shade.weather.borderFade", 6f, 0f, 16f);
	}

	/** Clears state so {@link #fadeAt(int, int)} returns 1 (vanilla alpha). */
	public static void clear() {
		uniformFull = true;
	}

	/** Whether the current frame hit the all-wet fast path (for tests/diagnostics). */
	public static boolean isUniformFull() {
		return uniformFull;
	}

	/**
	 * Starts a frame grid covering {@code [camX - extent, camX + extent]} x {@code [camZ - extent, camZ + extent]}.
	 * All cells start as unknown (0).
	 */
	public static void begin(int camX, int camZ, int extent) {
		int s = extent * 2 + 1;
		int len = s * s;
		if (cellState.length < len) {
			cellState = new byte[len];
			dist = new short[len];
			fade = new float[len];
		}
		Arrays.fill(cellState, 0, len, (byte) 0);
		originX = camX - extent;
		originZ = camZ - extent;
		side = s;
		uniformFull = true;
	}

	/** Marks a world column as wet (true) or dry/NONE (false). Out-of-grid coordinates are ignored. */
	public static void setWet(int x, int z, boolean wet) {
		int lx = x - originX, lz = z - originZ;
		if (lx < 0 || lz < 0 || lx >= side || lz >= side) return;
		cellState[lz * side + lx] = wet ? (byte) 1 : (byte) 2;
	}

	/** Returns the recorded state at (x, z): 0 = unknown, 1 = wet, 2 = dry. */
	public static int stateAt(int x, int z) {
		int lx = x - originX, lz = z - originZ;
		if (lx < 0 || lz < 0 || lx >= side || lz >= side) return 0;
		return cellState[lz * side + lx];
	}

	/**
	 * Runs a 2-pass Chamfer 3-4 Euclidean distance transform from all dry cells and fills the smoothstep fade table.
	 * If no cell is marked dry or {@code fadeWidth <= 0}, marks {@link #uniformFull} = true and skips the transform.
	 */
	public static void compute(float fadeWidth) {
		if (fadeWidth <= 0f || side <= 0) {
			uniformFull = true;
			return;
		}
		int len = side * side;
		boolean anyDry = false;
		for (int i = 0; i < len; i++) {
			if (cellState[i] == 2) {
				dist[i] = 0;
				anyDry = true;
			} else {
				dist[i] = INF;
			}
		}
		if (!anyDry) {
			uniformFull = true;
			return;
		}
		int s = side;
		// Pass 1: top-left -> bottom-right (cardinal +3, diagonal +4 -> /3 approximates Euclidean blocks)
		for (int z = 0; z < s; z++) {
			int row = z * s;
			for (int x = 0; x < s; x++) {
				int idx = row + x;
				int d = dist[idx];
				if (d == 0) continue;
				if (x > 0) d = Math.min(d, dist[idx - 1] + 3);
				if (z > 0) {
					int up = idx - s;
					d = Math.min(d, dist[up] + 3);
					if (x > 0) d = Math.min(d, dist[up - 1] + 4);
					if (x + 1 < s) d = Math.min(d, dist[up + 1] + 4);
				}
				dist[idx] = (short) d;
			}
		}
		// Pass 2: bottom-right -> top-left
		for (int z = s - 1; z >= 0; z--) {
			int row = z * s;
			for (int x = s - 1; x >= 0; x--) {
				int idx = row + x;
				int d = dist[idx];
				if (d == 0) continue;
				if (x + 1 < s) d = Math.min(d, dist[idx + 1] + 3);
				if (z + 1 < s) {
					int dn = idx + s;
					d = Math.min(d, dist[dn] + 3);
					if (x > 0) d = Math.min(d, dist[dn - 1] + 4);
					if (x + 1 < s) d = Math.min(d, dist[dn + 1] + 4);
				}
				dist[idx] = (short) d;
			}
		}
		// Smoothstep over [0.5, fadeWidth + 0.5] blocks: d=0 -> 0, d=1 -> ~0.03 (soft misty fringe), d>=fadeWidth+0.5 -> 1.
		float invSpan = 1f / fadeWidth;
		for (int i = 0; i < len; i++) {
			int d3 = dist[i];
			if (d3 == 0) {
				fade[i] = 0f;
			} else {
				float blocks = d3 * (1f / 3f);
				float t = Math.clamp((blocks - 0.5f) * invSpan, 0f, 1f);
				fade[i] = t * t * (3f - 2f * t);
			}
		}
		uniformFull = false;
	}

	/** Per-column alpha multiplier in [0, 1]. O(1), always 1f on the all-wet fast path or outside the grid. */
	public static float fadeAt(int x, int z) {
		if (uniformFull) return 1f;
		int lx = x - originX, lz = z - originZ;
		if (lx < 0 || lz < 0 || lx >= side || lz >= side) return 1f;
		return fade[lz * side + lx];
	}
}
