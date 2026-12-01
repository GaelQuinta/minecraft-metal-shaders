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

/**
 * Cloudlike fog settings. Everything that shapes the look is live (the accessors below, mcopt.shade.fog.* and the two user
 * knobs), so a session can A/B it without a restart; only {@code mcopt.shade.fog} itself is a startup one.
 *
 * <p>The keys' DEFAULTS and RANGES live in {@link FogDefaults}, which is also what the settings screen reads: the module and
 * the menu cannot drift apart, because there is only one copy of each number. What is listed here is what each knob does.
 *
 * <ul>
 * <li>{@code mcopt.shade.fog} (true): the module. Off, no pass is encoded and the analytic haze is exactly as before it
 * existed.</li>
 * <li>{@code mcopt.shade.fog.scale} (0.5): the march resolution against the render target. The medium is large and soft, so a
 * half is plenty; the composite upsamples it.</li>
 * <li>{@code mcopt.shade.fog.steps} (24): the most march samples per pixel; a ray that crosses less of the band uses fewer
 * (about two blocks a step), so a short crossing is cheap.</li>
 * <li>{@code mcopt.shade.fog.dist} (0 = the render distance's fog end): how far the march runs, blocks.</li>
 * <li>{@code mcopt.shade.fog.sigma} (0.13): extinction at density 1, 1/block, before the player's haze slider. The one
 * thickness knob: T = exp(-sigma x distance) through a fully dense bank, so 0.13 is T 0.07 at 20 blocks.</li>
 * <li>{@code mcopt.shade.fog.base} (+1 over sea level, y 64) and {@code .lid} (22): the band's floor as an offset from sea
 * level, and its thickness in blocks. The band has an ALTITUDE OF ITS OWN: the same slab of air for every pixel, so fog does
 * not change when you climb and looking up sees the same medium as looking down. Raise {@code base} to lift the deck, or
 * raise {@code lid} to make it deeper.</li>
 * <li>{@code mcopt.shade.fog.weatherScale} (8): the cumulus weather map's frequency multiplier. Its cells are ~250 blocks at
 * 8 blocks per texel, which across a valley is a constant; at 8x they are ~31 blocks, so a valley holds a few distinct banks.
 * This is the single most important number for "does it look like clouds" - it is where the banks come from.</li>
 * <li>{@code mcopt.shade.fog.type} (0.15): the cloud type, 0 = a flat deck, 1 = towering. Low keeps the banks flat with only
 * their cores standing up.</li>
 * <li>{@code mcopt.shade.fog.erosion} (0.75) and {@code .wisps} (0.55): how hard the billows and the fine layer eat the thin
 * edges. The erosion is weighted by how thin the medium is there, which is what frays the crowns into separate tongues while
 * the body stays solid.</li>
 * <li>{@code mcopt.shade.fog.coverage} (0.72): how much of the weather map holds a bank.</li>
 * <li>{@code mcopt.shade.fog.edge} (1.0): the density edges' exponent, before the height-dependent sharpening.</li>
 * <li>{@code mcopt.shade.fog.blend} (0.85): the temporal history's weight. 0 draws the raw march (noisier, but a valid A/B).</li>
 * <li>{@code mcopt.shade.fog.burnOff} (1, live, 0..1): how far the dawn fog burns off. At 1 the medium is whole through the
 * night and the first hours of sun, then goes in the order a real bank goes: the weather map's coverage falls first, so the
 * sheet breaks into a few separate wisps and SHRINKS rather than merely fading; the billow erosion climbs, so what is left is
 * torn into tongues; and the density is the last thing to go. It is gone by the time the sun is 22 degrees up and is back
 * from dusk, so an evening fog forms instead of switching on at sunset. Rain holds it (the ground does not warm). 0 = a fog
 * that stays all day. ShadeLook.fogBurn carries the curve; this is the player's share of it.</li>
 * <li>{@code mcopt.shade.fog.hazeResidual} (0): how much of the analytic haze survives once the fog has taken the distance
 * over. 0 = the marcher is the only fog, which is the point; raise it to blend them.</li>
 * </ul>
 */
final class FogConfig {
	/**
	 * The module (startup): ON by default, like the clouds.
	 *
	 * This was false through three rounds of "it still looks like haze", and that was the whole reason: nothing in this repo
	 * sets mcopt.shade.fog, so the flag was never turned on, ShadeFog.frame() returned on its first line, and no fog pass was
	 * ever encoded. What was on screen the whole time was the analytic haze this module exists to replace. A fog module whose
	 * default is off cannot be evaluated by looking at the game.
	 *
	 * Still switchable off with -Dmcopt.shade.fog=false. Requires HDR like every other before-tonemap module, because it
	 * composites into the HDR world target.
	 */
	static final boolean ENABLED = flag("mcopt.shade.fog", true) && mcopt.metal.shade.ShadeConfig.HDR;

	private FogConfig() {
	}

	/**
	 * The march resolution against the render target, live: the fog's targets are reallocated when it changes (mc_fog.m
	 * compares the size each frame and rebuilds them), so it does not need a restart.
	 */
	static float scale() {
		return FogDefaults.live("scale");
	}

	/** The march's step budget, live (it is only a count, not a buffer size). */
	static int steps() {
		return Math.round(FogDefaults.live("steps"));
	}

	/** true/false from a system property; default when unset. */
	static boolean flag(String key, boolean def) {
		return Boolean.parseBoolean(System.getProperty(key, Boolean.toString(def)));
	}

	/** The march's end (blocks): the player's setting, else the render distance's fog end, else a default. */
	static float dist(float fogRenderEnd) {
		float set = FogDefaults.live("dist");
		if (set > 0f) return set;
		return fogRenderEnd > 16f && fogRenderEnd < 1e5f ? Math.min(fogRenderEnd, 512f) : 192f;
	}

	static String describe() {
		return "fog " + (ENABLED ? "on" : "off") + ", scale " + scale() + ", steps " + steps();
	}
}
