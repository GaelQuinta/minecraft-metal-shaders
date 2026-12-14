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
package mcopt.metal.shade.ao;

/**
 * What ShadeLook packs for the ambient occlusion (ShadeLook.ao): a class of its own, free of game classes, because
 * ShadeLook.pack runs in the offline checks (tools/shade/lightingcheck). ShadeAo sets it once a frame. Render thread only.
 */
public final class AoLook {
	/** This frame's strength for the terrain (0 = no AO: none written last frame, or the effect off). */
	public static float strength;
	/** The part of the history that frame drew (its live size over the texture's: TAAU dynamic resolution), x and y. */
	public static float fracX = 1f, fracY = 1f;
	/** (phase C) The contact shadows' strength on the sun's shadow (0 = none). */
	public static float contact;

	private AoLook() {
	}
}
