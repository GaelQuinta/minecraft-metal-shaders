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
package mcopt.metal.shade.light;

/**
 * (realistic, soft edges) The block occupancy window whose bits the GPU holds (DynLights writes it at each upload, ShadeLook
 * packs it as ShadeLook.occOrigin). A class of its own, free of game classes: ShadeLook.pack runs in the offline checks
 * (tools/shade/lightingcheck), where loading DynLights would fail on its Minecraft imports. Render thread only.
 */
public final class OccWindow {
	private static final int[] ORIGIN = new int[4];

	private OccWindow() {
	}

	/** The window's min block corner (x, y, z) of the copy on the GPU; valid false = none (module off, no copy yet). */
	static void set(int x, int y, int z, boolean valid) {
		ORIGIN[0] = x;
		ORIGIN[1] = y;
		ORIGIN[2] = z;
		ORIGIN[3] = valid ? 1 : 0;
	}

	/** Copies the window into out[0..3]: min block corner xyz, w 1 = valid, 0 = no occupancy (the soft edges stay off). */
	public static void get(int[] out) {
		System.arraycopy(ORIGIN, 0, out, 0, 4);
	}
}
