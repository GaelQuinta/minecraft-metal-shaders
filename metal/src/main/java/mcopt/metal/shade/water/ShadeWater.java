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
package mcopt.metal.shade.water;

import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import mcopt.metal.shade.Shade;
import mcopt.metal.shade.ShadeMsl;
import org.lwjgl.system.MemoryUtil;

/**
 * Native shading's water and reflections module (shader bible E14, E15 basics, E26 surface): animated waves, Fresnel,
 * screen-space reflections with a sky fallback, refraction, Beer-Lambert absorption from the biome's water colour,
 * shoreline foam, caustics on the bottom, and the surface seen from below (Snell's window, total internal reflection).
 *
 * <p>How it plugs in:
 * <ul>
 * <li>The scene copy (bible hook H6): MetalRenderPass.setPipeline calls {@link #capture} when a main pass (one with depth)
 * switches to {@code sodium:pipeline/translucent_terrain}; mcwater.m copies colour attachment 0 and depth there.</li>
 * <li>The shader: ShadeMsl.terrain prepends {@link #prelude} (defines + water.metal) to the translucent terrain fragment
 * only; sodium_terrain.fs.metal's water branch calls shadeWaterSurface (water.metal) when SHADE_WATER is defined.</li>
 * <li>The bindings (texture 18/19, buffer 23, fragment stage): {@link #bind} on every encoder ShadeBindings binds.</li>
 * <li>Per frame: {@link #frame} from ShadeFrameUpdater (WaterFrame has the game-typed part: sprite rectangles, the water
 * surface above the eye).</li>
 * </ul>
 *
 * <p>Flags (system properties or config/mcopt.properties, read once at startup; all need mcopt.shade=true):
 * <ul>
 * <li>{@code mcopt.shade.water} (true): the module. False = M1's still-water stand-in, byte-identical shaders.</li>
 * <li>{@code mcopt.shade.ssr} (true): screen-space reflections (false: sky and sun reflections only).</li>
 * <li>{@code mcopt.shade.ssrSteps} (24): SSR march steps (4-64), plus 4 binary refinement steps. With quad SSR the four
 * pixels of a quad share them (6 each).</li>
 * <li>{@code mcopt.shade.ssrQuad} (true): the 2x2 pixels of a quad trace one reflection ray together (half-resolution SSR
 * at a quarter of the cost; false: one ray per pixel).</li>
 * <li>{@code mcopt.shade.ssrDist} (512): SSR maximum ray length in blocks (the march is in screen space, so a long ray costs
 * no more steps; it lets distant hills and shores mirror in open water at sunset).</li>
 * <li>{@code mcopt.shade.waterWaves} (1.0): wave strength (0 = flat mirror).</li>
 * <li>{@code mcopt.shade.caustics} (true): caustics on the bottom seen through the surface.</li>
 * <li>{@code mcopt.shade.waterFoam} (true): shoreline foam.</li>
 * <li>{@code mcopt.shade.waterReflect} (1.0): reflection strength (artistic scale on the Fresnel term).</li>
 * <li>{@code mcopt.shade.waterDetail} (true, M2.1): fine ripples (their own faster baked layer), pixel-scale ripple pattern, calmer long
 * waves, softer refraction.</li>
 * <li>{@code mcopt.shade.ssrEdge} (true, M2.1): reflections reach the left and right screen edges.</li>
 * <li>{@code mcopt.shade.waterClock} (true, M2.1): the waves run on real time (smooth) instead of the game time.</li>
 * <li>{@code mcopt.shade.glossy} (false, opt-in until checked in game: the bench world has no ice or stained glass): stained
 * glass, ice, slime and honey get mirror reflections (sky, SSR, sun) too.</li>
 * </ul>
 *
 * <p>Free of game types (ShadeMsl, which the shade mixin plugin loads early, reads {@link #prelude}).
 */
public final class ShadeWater {
	/**
	 * (1.2.9, water phase 2 proposal; not in the menu yet) -Dmcopt.shade.water.quality=fast: the cheap water for weaker Macs, as
	 * defaults for the settings it bundles (a value the player or the config set is kept): no reflection reprojection, the plain
	 * shadow on water, no side reflections (their code then compiles out: ShadeLean.waterOff), and the far water from 96 blocks
	 * (no scene reflections, rendered sky, soft shadow or reprojection there).
	 */
	/**
	 * (1.2.9, issue #68) Water quality, live: mcopt.shade.water.quality = normal (default: the look as released), fast (its own compiled
	 * variant, water.metal SHADE_WOFF_FAST: the sky reflection without the on-screen sky, Fresnel, glint, fine ripples, caustics, the
	 * body and bottom, the plain shadow; no scene reflections, panorama, reflection reprojection, swell or foam, and no depth pyramid
	 * or panorama pass), or auto (fast on GPUs of 8 cores or fewer: the M1 / M2 class, Profile.gpuCores).
	 * -Dmcopt.shade.water.fastNoCopy=true (live, proposal): fast without the scene copy and the pass split, the water blended over the
	 * scene (M1's stand-in, terrain_own.metal shadeWater).
	 */
	/** Default water quality: Fast on <=8-core Performance, Medium on >=9-core Performance, Normal on Balanced+. */
	public static String defaultQuality() {
		if (Shade.TIER == 0) return mcopt.metal.Profile.smallGpu() ? "fast" : "medium";
		return "normal";
	}

	public static boolean fast() {
		if (!ON) return false;
		String q = mcopt.metal.shade.Live.s("mcopt.shade.water.quality", defaultQuality());
		if ("fast".equalsIgnoreCase(q)) return true;
		if (!"auto".equalsIgnoreCase(q)) return false;
		return mcopt.metal.Profile.smallGpu();
	}

	/** (1.2.9) Water quality Medium: Normal without the scene and side reflections (compiled out: WOFF_SSR, WOFF_PANO), the sky's stays. */
	public static boolean medium() {
		return ON && "medium".equalsIgnoreCase(mcopt.metal.shade.Live.s("mcopt.shade.water.quality", defaultQuality()));
	}

	static boolean fastNoCopy() {
		return fast() && Boolean.getBoolean("mcopt.shade.water.fastNoCopy");
	}
	/** The module's flag on its own (what ShadeMsl assembles the MSL by; validation tools run without mcopt.shade). */
	public static final boolean MODULE = Boolean.parseBoolean(System.getProperty("mcopt.shade.water", "true"));
	/**
	 * (2026-12-19) mcopt.shade.water.starRefl (percent, 100 = as released) and .starReflSoft (default on): the stars' share of the
	 * sky the water mirrors, as a code 0-200 (water.metal shadeWaterStarKeep, packed in the fraction of the water params' far.z;
	 * ShadeLook user1.y bits 8-15 for Distant Horizons' sea). 0 = untouched; 1-99 the percent; 101-200 the percent + 101 when the
	 * waves spread the stars.
	 * The water mirrored the screen's stars at full strength, so a still lake showed them as bright as the sky above (seen in game
	 * 2026-12-19); a real lake reflects a few per cent of a star's light and its ripples break it up.
	 */
	public static int starReflCode() {
		int pct = Math.clamp(mcopt.metal.shade.Live.i("mcopt.shade.water.starRefl", 100), 0, 100);
		// 0 is "untouched" in both readers (a block packed without the code): 0 % without the spread is sent as 1 %
		return pct == 100 ? 0 : mcopt.metal.shade.Live.b("mcopt.shade.water.starReflSoft", true) ? pct + 101 : Math.max(pct, 1);
	}

	/** This frame's water leaves out or moves the stars it mirrors: starRefl below 100, in the overworld, once they are out (water.metal's own test). */
	public static boolean starsNow() {
		if (starReflCode() == 0 || mcopt.metal.shade.ForeignSky.now()) return false; // (issue #216: another mod's sky has its own stars)
		mcopt.metal.shade.ShadeFrame f = Shade.frame();
		return f.dimension == mcopt.metal.shade.ShadeFrame.DIM_OVERWORLD && f.sunDir.y < -0.08f; // (the shader's -0.10, a little early: the variant is built by then)
	}

	/** The module is live: shading on and the flag on. The backend's hooks test this static final. */
	public static final boolean ON = Shade.ENABLED && MODULE;
	public static final boolean SSR = Boolean.parseBoolean(System.getProperty("mcopt.shade.ssr", "true"));
	/** Preset defaults (Shade.TIER): quad-shared (half-resolution) SSR except ultra; steps 16 / 24 / 24 / 32 (TAAU integrates the per-frame step jitter). */
	public static boolean SSR_QUAD = Boolean.parseBoolean(System.getProperty("mcopt.shade.ssrQuad", Shade.TIER >= 3 ? "false" : "true"));
	public static int SSR_STEPS = Math.clamp(Integer.getInteger("mcopt.shade.ssrSteps", new int[] {16, 24, 24, 32}[Shade.TIER]), 4, 64);
	/**
	 * 1.2.7 candidate 8 {@code mcopt.shade.water.ssrExact} (true; Gael: the mirrored trees and houses flicker): every pixel traces its
	 * own mirrored ray to the pixel, without jitter, through a small pyramid of the depth copy (water.metal SHADE_SSR_HIER) instead
	 * of the 16-32 jittered steps shared by a 2x2 quad, which found or stepped over whatever stood between two steps by the frame.
	 * {@code .ssrExactThick} (2): what a crossing may be behind a surface and still hit it, blocks; {@code .ssrExactBudget} (32; 8 in candidate 8, which left a strip of sky beside anything near the camera): the
	 * 16-pixel intervals a ray may open. false = candidate 7's march (ssrQuad, ssrSteps, ssrLane, ssrJitterFrame apply to it only).
	 */
	public static final boolean SSR_EXACT = Boolean.parseBoolean(System.getProperty("mcopt.shade.water.ssrExact", "true"));
	private static final float SSR_EXACT_THICK = Math.clamp(floatProperty("mcopt.shade.water.ssrExactThick", 2f), 0.1f, 64f);
	// All presets retain the original 32 intervals. An explicit reflection slider applies to both tracers.
	public static int SSR_EXACT_BUDGET = exactBudget(Integer.getInteger("mcopt.shade.ssrSteps") == null ? 32 : SSR_STEPS);

	public static int exactBudget(int fallback) {
		return Math.clamp(Integer.getInteger("mcopt.shade.water.ssrExactBudget", fallback), 1, 160);
	}
	/**
	 * 1.2.7 candidate 9 (Gael: particles mirrored as streaks from under water) {@code mcopt.shade.water.ssrThin} (true): a thing under
	 * about half a block on screen gets no thickness in the exact march and never stands in for what a ray passed behind
	 * (water.metal shadeSsrhSmall).
	 */
	private static final boolean SSR_THIN = Boolean.parseBoolean(System.getProperty("mcopt.shade.water.ssrThin", "true"));
	/**
	 * 1.2.7 candidate 8 {@code mcopt.shade.water.pano} (true; Gael: the reflections at the screen's sides are cut off while turning or
	 * moving): a panorama of what the view has shown, by direction (ShadeWaterPano, water.metal SHADE_WATER_PANO), which mirrored
	 * rays that leave the screen are marched through. HDR with TAA only (it is made from the TAA's history and depth). Live:
	 * {@code mcopt.shade.water.reflPano} (1; 0 = the sky there, as before). The settings screen's switch is {@code mcopt.shade.water.reflSides}
	 * (ShadeWaterPano.on, live).
	 */
	public static final boolean PANO = Boolean.parseBoolean(System.getProperty("mcopt.shade.water.pano", "true"));

	/** The panorama's share for ShadeWaterParams.mirror.z: 0 while it holds nothing, + 2 when it also stands in past the screen's top. */
	private static float panoShare() {
		float share = ShadeWaterPano.ready() ? mcopt.metal.shade.Live.f("mcopt.shade.water.reflPano", 1f, 0f, 1f) : 0f;
		// Default on Ultra (TIER >= 3): costs ~0.32 ms on Balanced over open water (M4 1440p A/B), live-overridable on any preset.
		return share > 0f && mcopt.metal.shade.Live.b("mcopt.shade.water.reflTop", mcopt.metal.shade.Shade.TIER >= 3) ? share + 2f : share;
	}

	public static final float SSR_DIST = Math.clamp(floatProperty("mcopt.shade.ssrDist", 512f), 8f, 1024f);
	public static final float WAVES = Math.clamp(floatProperty("mcopt.shade.waterWaves", 1f), 0f, 4f);
	public static final boolean CAUSTICS = Boolean.parseBoolean(System.getProperty("mcopt.shade.caustics", "true"));
	/** (1.2.8) The default gain of the caustics' bright lines seen from above the water (mcopt.shade.water.causticGain, live). */
	static final float CAUSTIC_GAIN = 2.5f;
	public static final boolean FOAM = Boolean.parseBoolean(System.getProperty("mcopt.shade.waterFoam", "true"));
	public static final float REFLECT = Math.clamp(floatProperty("mcopt.shade.waterReflect", 1f), 0f, 2f);
	public static final boolean GLOSSY = Boolean.parseBoolean(System.getProperty("mcopt.shade.glossy", "false"));
	/**
	 * M2 HDR: reflections read last frame's finished HDR world (ShadeResources.prevScene): SSR hit colours (clouds,
	 * translucents, far LODs included) and the rendered sky in the reflected direction where it is on screen.
	 */
	/** The waves baked once per frame into a mipmapped texture (false: 7 analytic waves per pixel, as on m2-water). */
	public static final boolean BAKE = Boolean.parseBoolean(System.getProperty("mcopt.shade.waterBake", "true"));
	/**
	 * The baked wave texture's size (mcopt.shade.waterBakeSize; preset default 512 for performance and balanced, 1024 for
	 * quality and ultra): 512 still gives the shortest wave (0.62 blocks) about 5 texels, at a quarter of the bake's cost.
	 */
	public static int BAKE_SIZE = Integer.getInteger("mcopt.shade.waterBakeSize", Shade.TIER >= 2 ? 1024 : 512) >= 1024 ? 1024 : 512;
	public static final boolean SSR_PREV = Boolean.parseBoolean(System.getProperty("mcopt.shade.ssrPrev", "true"));
	/**
	 * M2.1: fine ripples (a second, smaller and rotated sample of the baked waves), a pixel-scale ripple pattern near the camera
	 * (1/16-block cells, smooth in time), calmer long waves and a smaller refraction shift (false: M2's surface).
	 */
	public static final boolean DETAIL = Boolean.parseBoolean(System.getProperty("mcopt.shade.waterDetail", "true"));
	/** The fine-ripple layer's bake size (256 or 512) and whether it bakes the 7 extra waves too (dev knobs for pricing). */
	public static final int DETAIL_SIZE = Integer.getInteger("mcopt.shade.waterDetailSize", 256) >= 512 ? 512 : 256;
	/** (FT1.3: on by default with the photon style, whose stronger ripples showed the 7 main waves' lattice) */
	private static final boolean DETAIL_EXTRAS = Boolean.parseBoolean(System.getProperty("mcopt.shade.waterDetailExtras",
		String.valueOf(!"m21".equals(System.getProperty("mcopt.shade.water.style", "photon")))));
	/** Distance (blocks) beyond which the fine ripples are not sampled (faded from 0.6x of it). */
	/** Footprint (blocks/pixel) where the pixel pattern ends (dev knob). */
	private static final String PATTERN_FAR = System.getProperty("mcopt.shade.waterPatternFar", "0.075");
	private static final int DETAIL_FAR = Math.clamp(Integer.getInteger("mcopt.shade.waterDetailFar",
		"m21".equals(System.getProperty("mcopt.shade.water.style", "photon")) ? 96 : 112), 32, 512); // FT1.3: ripples a little farther out (160 cost ~0.3 ms over the lake, run wpq)
	/**
	 * M2.1: SSR reaches the left and right screen edges: rays that leave through a side keep marching on the edge column,
	 * no side fade on hits, and the far-end fade goes by distance instead of screen length (false: M2's SSR edges).
	 */
	public static final boolean SSR_EDGE = Boolean.parseBoolean(System.getProperty("mcopt.shade.ssrEdge", "true"));
	/**
	 * FT1.2 {@code mcopt.shade.water.edgeRefl} (true; Gael: mirrored clouds deformed at the screen edges and appeared / vanished
	 * there while turning): with the volumetric clouds' reflection dome, the mirrored sky fades into the dome over the last 1/8
	 * of the screen at the sides and the top instead of the edge column standing in past a side, the dome read along the same
	 * calm direction as the rendered sky; and SSR hits that last frame did not see (turning) are hazed like the others. false = M3.4.
	 */
	public static final boolean EDGE_REFL = Boolean.parseBoolean(System.getProperty("mcopt.shade.water.edgeRefl", "true"));
	/**
	 * FT2.6 (Gael's FT2.5 lake: white blocks in the mirrored forest on the old coarse 24-step march): the SSR march's thickness
	 * in steps' depth extents ({@code mcopt.shade.water.ssrThick}) and, with no hit, the first crossing behind something instead
	 * of the sky ({@code mcopt.shade.water.ssrBehind}).
	 * <p>2.0.1d: with the exact per-pixel hierarchical march ({@link #SSR_EXACT}, 2-px steps), {@code ssrBehind=true} pinned rays
	 * passing underneath overhanging tree canopies and roof eaves onto the bottom row of swaying leaves, drawing noisy flickering
	 * vertical curtains all the way to the shoreline (Photon MIT, Spectrum, Complementary and BSL never accept unbounded behind-hits).
	 * With {@link #SSR_EXACT}, {@code ssrBehind} now defaults to {@code false} and {@code ssrThick} to {@code 1.5} (every continuous
	 * surface crossing lies within 1.0 step extent, while preventing wide-lake overhangs from smearing tens of blocks deep); the legacy
	 * coarse march ({@code ssrExact=false}) keeps {@code ssrBehind=true} and {@code ssrThick=3.0}.
	 */
	public static final float SSR_THICK = Math.clamp(floatProperty("mcopt.shade.water.ssrThick", SSR_EXACT ? 1.5f : 3f), 0.5f, 8f);
	public static final boolean SSR_BEHIND = Boolean.parseBoolean(System.getProperty("mcopt.shade.water.ssrBehind", String.valueOf(!SSR_EXACT)));
	/**
	 * 1.2.7 (water.metal SHADE_SSR_TOP): how far past the top screen edge (NDC) the march goes on against the top row, fading to
	 * nothing there (mcopt.shade.water.ssrTop, 0.15; 0 = candidate 3: the top edge ends it; candidate 4 went 0.5 at half weight and
	 * streaked the top row down the water when looking down at a lake).
	 */
	public static final float SSR_TOP = Math.clamp(floatProperty("mcopt.shade.water.ssrTop", 0.15f), 0.001f, 1f);
	/** (candidate 7, water.metal SHADE_SSR_SIDE / _END) past a side edge: how far (NDC; mcopt.shade.water.ssrSide, 0.25; M2.1 1) and the weight kept there (.ssrSideEnd, 0; M2.1 0.5), a quadratic fade between. */
	public static final float SSR_SIDE = Math.clamp(floatProperty("mcopt.shade.water.ssrSide", 0.25f), 0.001f, 1f);
	public static final float SSR_SIDE_END = Math.clamp(floatProperty("mcopt.shade.water.ssrSideEnd", 0f), 0f, 1f);
	/** (candidate 7) the mirrored image's temporal reprojection's code (water.metal SHADE_WATER_RTR; mcopt.shade.water.rtr, startup). */
	public static final boolean RTR = Boolean.parseBoolean(System.getProperty("mcopt.shade.water.rtr", "true"));
	/**
	 * (2026-11-06, work/notes/2026-11-06/rhist.md) {@code mcopt.shade.water.reflHist} (false, startup): the mirrored image keeps a history
	 * of its own (water.metal SHADE_WATER_RHIST: the reflection term before the Fresnel, reprojected where the point behind the mirror
	 * was last frame; two RGBA16F textures at the world target's size, mcwater.m). Needs the HDR world and TAAU. Live once compiled in:
	 * {@code mcopt.shade.water.reflHistK} (0.85, its weight; 0 = off, the image as without it) and {@code .reflHistBox} (1, the
	 * scale of the clamp box around this 2x2 quad's reflections).
	 */
	public static final boolean RHIST = Boolean.parseBoolean(System.getProperty("mcopt.shade.water.reflHist", "false"))
		&& mcopt.metal.shade.ShadeConfig.HDR && mcopt.metal.shade.taa.TaaConfig.ENABLED;
	/**
	 * (2026-11-06, research-taa-flicker.md fix 5) {@code mcopt.shade.water.mirrorAA} (false, startup): the ripples a pixel can't resolve
	 * (the shading normal's spread over the 2x2 quad) calm the mirrored images' normal and widen the glint (water.metal
	 * SHADE_WATER_MIRROR_AA). Live once compiled in: {@code mcopt.shade.water.mirrorAAStrength} (1; 0 = the image as without it).
	 */
	public static final boolean MIRROR_AA = Boolean.parseBoolean(System.getProperty("mcopt.shade.water.mirrorAA", "false"));
	/**
	 * FT1.3 {@code mcopt.shade.water.style}: "photon" (default; Gael: "reflejos pixeleados", "agua como el mar de Photon"):
	 * smooth ripples without M2.1's 1/16-block cells and crest pattern, calmer in clear weather (mcopt.shade.water.calm, 0.55
	 * of the M2.1 slopes; rain brings them back), patches of calmer and rougher water, flatter at grazing angles (a near-mirror
	 * far surface, sharp reflections). "m21" = M3.4's water.
	 */
	public static final boolean SMOOTH = !"m21".equals(System.getProperty("mcopt.shade.water.style", "photon"));
	/** The long waves' calm in clear weather at startup (mcopt.shade.water.calm, 0.05..2; 2026-11-02: read every frame, {@link #frame}). */
	static final float CALM = Math.clamp(floatProperty("mcopt.shade.water.calm", 0.55f), 0.05f, 2f);
	/** FT1.3 style photon: the fine ripples' slopes in clear weather (mcopt.shade.water.ripple, x the M2.1 detail layer; read every frame too). */
	static final float RIPPLE = Math.clamp(floatProperty("mcopt.shade.water.ripple", 2.0f), 0f, 3f);
	/**
	 * M3: the sun glint's distance widening (normals averaging out across a pixel) only at grazing views; from high up the
	 * widened glint of a low sun was a broad glow cut into bright rectangles by the terrain's shadows (false: M2.1's glint).
	 */
	public static final boolean GLINT_GRAZE = Boolean.parseBoolean(System.getProperty("mcopt.shade.waterGlintGraze", "true"));
	/**
	 * M3.4 (Gael, 2026-10-08: "sombras cuadradas en el agua" at sunset): the radius in blocks over which the shadow on an
	 * up-facing water surface is softened (shade_common.metal shadeShadowSoft: 8 taps on the water plane, turned per pixel and
	 * frame). The long shadows of blocky terrain under a low sun cut the sun's glint on the water along their block outline;
	 * waves and the sun's size blur that edge in reality. mcopt.shade.waterShadowSoft (read every frame): 0 = M3.3.
	 */
	public static float shadowSoft() {
		if (!ON || fast()) return 0f;
		String v = System.getProperty("mcopt.shade.waterShadowSoft");
		if (v == null) return SHADOW_SOFT_DEFAULT;
		try {
			return Math.clamp(Float.parseFloat(v.trim()), 0f, 8f);
		} catch (NumberFormatException e) {
			return SHADOW_SOFT_DEFAULT;
		}
	}

	/**
	 * FT2.8 (audit idx 97): the soft shadow's penumbra growth with the caster's height above the water, blocks of radius per block
	 * (shade_common.metal shadeShadowCascadeDisc: 0.125 = the full 2 blocks from casters 16 blocks up; banks a block or two above the
	 * water no longer darken a band along the shore). mcopt.shade.waterShadowContact, read every frame; 0 = M3.4's fixed disc.
	 */
	public static float shadowContact() {
		return Math.max(mcopt.metal.shade.vl.VlConfig.live("mcopt.shade.waterShadowContact", 0f), 0f);
	}

	/**
	 * (2026-11-02, water round 1: work/notes/2026-11-02/water/DESIGN.md, ROUND1.md) {@code mcopt.shade.water.swellCode} (false, startup):
	 * the round's per-pixel code compiled into the translucent terrain (water.metal SHADE_WATER_SWELL: the swell, its open-water map,
	 * the light through its crests; SHADE_WATER_GLITTER: the glint's glitter, unless {@code mcopt.shade.water.glitterCode} says
	 * otherwise). The water shader is bound by registers (code that never runs still costs ~0.1-0.3 ms), so it is out unless asked
	 * for; once in, everything it does is read every frame (mcopt.shade.water.swell, .swellMask, .swellFresnel, .swellRefl,
	 * .swellOpen, .swellGlow, .glitter) and its defaults are the look without it. Pricing the code's presence in one session:
	 * -Dmcopt.shade.leanDev=SHADE_WATER_SWELL (and/or SHADE_WATER_GLITTER) with mcopt.shade.leanDev.on (ShadeLean).
	 */
	public static final boolean SWELL_CODE = Boolean.parseBoolean(System.getProperty("mcopt.shade.water.swellCode", "true"));
	/** The glint's glitter's code (water.metal SHADE_WATER_GLITTER, live mcopt.shade.water.glitter): with the swell's unless set on its own. */
	public static final boolean GLITTER_CODE = Boolean.parseBoolean(System.getProperty("mcopt.shade.water.glitterCode", String.valueOf(SWELL_CODE)));
	static final boolean SWELL_DEV = mcopt.metal.shade.ShadeLean.DEV_DEFINES.contains("SHADE_WATER_SWELL ");

	/** Whether the swell's code is in some variant of the translucent terrain (its CPU side, the open-water map, is then worth running). */
	public static boolean swellCompiled() {
		return ON && (SWELL_CODE || SWELL_DEV);
	}

	/** (2026-11-02, S2) ShadeResources entry of the open-water map (shade_look.metal waterOpen). */
	static final int RES_OPEN = 9;
	/** The map's textures (WaterOpenScan's size, RGBA8, filled by the CPU): a ring, so a new map never overwrites one a frame in flight reads. */
	private static final long[] OPEN_TEX = new long[3];
	private static int openNext;
	private static boolean openFailed;
	/** The map's outer-ring mean for the water beyond it (ShadeWaterParams.swell2.x); < 0 = no map: the swell everywhere at its strength. */
	private static float openFar = -1f;

	/**
	 * (2026-11-02, S2) A new open-water map (WaterOpenScan): size x size RGBA8 in the direct buffer rgba (toroidal: texel (x mod size, z mod size)
	 * holds the 2x2-block cell (floor(X / 2), floor(Z / 2)); r = how open the water is there, 0..1), and far = its outer ring's mean, for
	 * the water beyond it. Uploaded into the next texture of a small ring and published as ShadeResources entry {@link #RES_OPEN}; HDR
	 * only (the terrain reads ShadeResources). Render thread.
	 */
	static void openMap(ByteBuffer rgba, int size, float far) {
		if (openFailed || !mcopt.metal.shade.ShadeConfig.HDR || !mcopt.metal.shade.ShadeRender.ready()) return; // (not set up yet: the next map)
		try {
			int i = openNext;
			if (OPEN_TEX[i] == 0) OPEN_TEX[i] = mcopt.metal.shade.ShadeRender.textureCpu(size, size, "mcopt shade water: open-water map " + i);
			mcopt.metal.shade.ShadeRender.upload(OPEN_TEX[i], 0, 0, size, size, MemoryUtil.memAddress(rgba), size * 4);
			openPending = OPEN_TEX[i];
			openPendingFar = far;
			openNext = (i + 1) % OPEN_TEX.length;
		} catch (Throwable e) {
			openFailed = true;
			openFar = -1f;
			System.out.println("[mcopt] shade: water open-water map failed, the swell is the same everywhere from now on: " + e);
		}
	}

	/** (2026-11-02, S2) No open-water map (off, a new world): the shader scales the swell by 1 everywhere. */
	static void openNone() {
		openFar = -1f;
		openPending = 0;
	}

	/** A map uploaded but not yet published (openMap runs before this frame's ShadeResources slot exists). */
	private static long openPending;
	private static float openPendingFar = -1f;

	/**
	 * (2026-11-03) Publishes the last uploaded open-water map as ShadeResources entry {@link #RES_OPEN}: right after the frame's
	 * ShadeBindings.nextSlot (ShadeFrameUpdater), as the other per-frame resources. openMap runs in WaterFrame.update, before it:
	 * publishing there wrote the entry into the slot the previous frame's encoders still read, which had made only the old map
	 * resident (Metal validation with Distant Horizons: GPU address faults, 2-3 a run).
	 */
	public static void publishOpen() {
		if (openPending == 0) return;
		mcopt.metal.shade.ShadeRender.resource(RES_OPEN, openPending);
		openFar = openPendingFar;
		openPending = 0;
	}

	/** M3.4: the default soft shadow radius on water (blocks). */
	static final float SHADOW_SOFT_DEFAULT = 2f;
	/** M2.1: the water animates on a real-time clock instead of the (server-corrected, tick-based) game time. */
	/**
	 * (1.2.9, water phase 2; off by default) The far water: its code is compiled in when -Dmcopt.shade.water.far (blocks, live once in)
	 * is set at start or -Dmcopt.shade.water.farCode=true; mcopt.shade.water.farCut lists what the far draw leaves out (water.metal
	 * SHADE_WFAR_*), mcopt.shade.water.farBand the near draw's fade band (blocks, live).
	 */
	static final boolean FAR_CODE = Boolean.getBoolean("mcopt.shade.water.farCode") || floatProperty("mcopt.shade.water.far", 0f) > 0f;
	public static boolean farCode() {
		return FAR_CODE;
	}

	static final String FAR_CUT = System.getProperty("mcopt.shade.water.farCut", "ssr,sky,shadow,rtr,detail,caus");

	public static final boolean CLOCK = Boolean.parseBoolean(System.getProperty("mcopt.shade.waterClock", "true"));
	/**
	 * The pipelines whose first use in a main pass triggers the scene copy: vanilla's translucent terrain (mcopt 0.3 port:
	 * Sodium's until 1.1; with mcopt's own terrain renderer the copy is taken where it starts its translucent draws instead).
	 */
	/** (26.4: "terrain_translucent" and its option postfixes, e.g. _multi_draw, _improved_fog; 26.3: translucent_terrain[_multidraw]) */
	public static final String TRANSLUCENT = "minecraft:pipeline/terrain_translucent";

	/** Whether pipelineName is one of the {@link #TRANSLUCENT} pipelines. */
	public static boolean translucentTerrain(String pipelineName) {
		return pipelineName.startsWith(TRANSLUCENT);
	}

	private static long state;
	private static boolean failed;
	private static final ByteBuffer PARAMS = ByteBuffer.allocateDirect(192).order(ByteOrder.nativeOrder()); // water.metal ShadeWaterParams
	private static int captures;

	/** Render thread only. The model may remap either water sprite, or publish zero rectangles during reload. */
	public static boolean matchesSprite(boolean flowing, float u0, float v0, float u1, float v1) {
		int at = flowing ? 16 : 0;
		return u0 < u1 && v0 < v1 && PARAMS.getFloat(at) == u0 && PARAMS.getFloat(at + 4) == v0
			&& PARAMS.getFloat(at + 8) == u1 && PARAMS.getFloat(at + 12) == v1;
	}

	private ShadeWater() {
	}

	private static float floatProperty(String key, float def) {
		try {
			return Float.parseFloat(System.getProperty(key, Float.toString(def)));
		} catch (NumberFormatException e) {
			return def;
		}
	}

	/** The MSL that goes after shade_common.metal in front of the translucent terrain fragment: flag defines + water.metal. */
	public static String prelude() {
		return prelude(SSR_STEPS, SSR_QUAD, BAKE_SIZE, SSR_EXACT_BUDGET);
	}

	public static String prelude(int steps, boolean quad, int bakeSize, int exactBudget) {
		StringBuilder b = new StringBuilder("#define SHADE_WATER 1\n");
		if (SSR) b.append("#define SHADE_SSR 1\n");
		if (quad) b.append("#define SHADE_SSR_QUAD 1\n");
		if (SSR_EXACT) b.append("#define SHADE_SSR_HIER 1\n#define SHADE_SSRH_THICK ").append(SSR_EXACT_THICK).append("\n#define SHADE_SSRH_BUDGET ").append(exactBudget).append('\n');
		// (candidate 9, Gael 2026-11-10) small things get no thickness (particles mirrored as streaks)
		if (SSR_EXACT && SSR_THIN) b.append("#define SHADE_SSRH_THIN 1\n");
		// (candidate 8) the quad searches together, each pixel finds its own hit (false: one shared hit, re-aimed per pixel)
		if (SSR_EXACT && Boolean.parseBoolean(System.getProperty("mcopt.shade.water.ssrOwn", "true"))) b.append("#define SHADE_SSRH_OWN 1\n");
		if (SSR_EXACT && Boolean.getBoolean("mcopt.shade.water.ssrExactDebug")) b.append("#define SHADE_SSRH_DEBUG 1\n"); // (-Dmcopt.shade.debug=10 shows the per-pixel march's work, without ssrQuad)
		b.append("#define SHADE_SSR_STEPS ").append(steps).append('\n');
		if (CAUSTICS) b.append("#define SHADE_CAUSTICS 1\n");
		if (FOAM) b.append("#define SHADE_FOAM 1\n");
		if (GLOSSY) b.append("#define SHADE_GLOSSY 1\n");
		if (SSR_PREV) b.append("#define SHADE_SSR_PREV 1\n");
		if (DETAIL) {
			b.append("#define SHADE_WATER_DETAIL 1\n#define SHADE_WATER_DETAIL_SIZE ").append(DETAIL_SIZE).append("\n#define SHADE_WATER_DETAIL_FAR ")
				.append(DETAIL_FAR).append(".0\n#define SHADE_WATER_PATTERN_FAR ").append(Float.parseFloat(PATTERN_FAR)).append('\n');
			if (DETAIL_EXTRAS) b.append("#define SHADE_WATER_DETAIL_EXTRAS 1\n");
		}
		if (SSR_EDGE) b.append("#define SHADE_SSR_EDGE 1\n");
		b.append("#define SHADE_SSR_THICK_K ").append(SSR_THICK).append("\n#define SHADE_SSR_BEHIND ").append(SSR_BEHIND ? 1 : 0)
			.append("\n#define SHADE_SSR_TOP ").append(SSR_TOP).append("\n#define SHADE_SSR_SIDE ").append(SSR_SIDE)
			.append("\n#define SHADE_SSR_SIDE_END ").append(SSR_SIDE_END).append('\n');
		// 2026-10-08: the SSR march decides in reversed-Z depth (same decisions, no division per step); false = FT1.3's march
		if (Boolean.parseBoolean(System.getProperty("mcopt.shade.water.rawz", "true"))) b.append("#define SHADE_SSR_RAWZ 1\n");
		// (FT2.8, audit idx 57/58) the RAWZ march's bisection in 2 rounds of 3 reads and its fallback kept as one float: same image,
		// -0.06..-0.09 ms in the lake spin (notes/ft28-2026-10-09 ssr28-*, 2 pairs); mcopt.shade.water.ssrLean=false: FT2.7's
		if (Boolean.parseBoolean(System.getProperty("mcopt.shade.water.ssrLean", "true"))) b.append("#define SHADE_SSR_LEAN2 1\n");
		// 2026-10-08: the live pricing switches (bits 21-23 of mcopt.shade.dev) only with -Dmcopt.shade.wdev=true (they cost ~0.09 ms
		// in the lake spin, price5c)
		if (Boolean.getBoolean("mcopt.shade.wdev")) b.append("#define SHADE_WDEV_ON 1\n");
		if (EDGE_REFL) b.append("#define SHADE_WATER_EDGE_REFL 1\n");
		if (SMOOTH && quad && Boolean.parseBoolean(System.getProperty("mcopt.shade.water.ssrLane", "true"))) b.append("#define SHADE_SSR_LANE 1\n");
		if (SMOOTH) b.append("#define SHADE_WATER_SMOOTH 1\n"); // (2026-11-02: calm and ripple are read every frame, ShadeWaterParams.swell2.zw)
		if (GLINT_GRAZE) b.append("#define SHADE_WATER_GLINT_GRAZE 1\n");
		if (SWELL_CODE) {
			b.append("#define SHADE_WATER_SWELL 1\n"); // (2026-11-02, water round 1)
			if (mcopt.metal.shade.ShadeConfig.HDR && Boolean.parseBoolean(System.getProperty("mcopt.shade.water.swellBake", "true")))
				b.append("#define SHADE_WATER_SWELL_BAKED 1\n");
		}
		if (GLITTER_CODE) b.append("#define SHADE_WATER_GLITTER 1\n");
		if (BAKE) b.append("#define SHADE_WAVE_BAKE 1\n#define SHADE_WAVE_BAKE_SIZE ").append(bakeSize).append('\n');
		// TAAU (mcopt.shade.taa): the world draws into a live sub-rect of fixed-size targets (so do the copies), and the SSR
		// jitter changes per frame for the temporal resolve to integrate. The sub-rect mapping is exact without TAAU too
		// (ShadeFrame.screen = the copy's size then).
		b.append("#define SHADE_WATER_SUBRECT 1\n");
		if (mcopt.metal.shade.taa.TaaConfig.ENABLED) b.append("#define SHADE_WATER_TAA 1\n");
		if (RTR && mcopt.metal.shade.taa.TaaConfig.ENABLED) b.append("#define SHADE_WATER_RTR 1\n");
		if (PANO && mcopt.metal.shade.taa.TaaConfig.ENABLED) b.append("#define SHADE_WATER_PANO 1\n"); // (candidate 8) reflections past the screen's sides
		if (RHIST) b.append("#define SHADE_WATER_RHIST 1\n"); // (2026-11-06) the reflection's own history
		if (MIRROR_AA) b.append("#define SHADE_WATER_MIRROR_AA 1\n"); // (2026-11-06) the ripple-aware mirror normal
		// (candidate 7, dev) mcopt.shade.water.ssrJitterFrame=false: the SSR step jitter fixed per pixel even with TAA (the flicker hunt)
		if (!Boolean.parseBoolean(System.getProperty("mcopt.shade.water.ssrJitterFrame", "true"))) b.append("#define SHADE_SSR_JITTER_STILL 1\n");
		// (1.2.9, issue #68) glass, ice and M1's stand-in as a call in the water's stage (terrain_own.metal shadeOwnOther): -0.26..-0.30 ms
		// over the sea on an M4, 12 of 12 interleaved pairs (notes/2026-11-23 wp-cold2); -Dmcopt.shade.water.coldOther=false: inline, as 1.2.8
		if (!"false".equals(System.getProperty("mcopt.shade.water.coldOther"))) b.append("#define SHADE_OWN_COLD_OTHER 1\n");
		if (FAR_CODE) { // (1.2.9, water phase 2: the far water's cuts, water.metal SHADE_WFAR_*)
			b.append("#define SHADE_WFAR_ANY 1\n");
			for (String c : FAR_CUT.split(",")) {
				String t = c.trim().toUpperCase(java.util.Locale.ROOT);
				if (t.matches("SSR|SKY|SHADOW|RTR|DETAIL|CAUS")) b.append("#define SHADE_WFAR_").append(t).append(" 1\n");
			}
		}
		return b.append(ShadeMsl.resource("water.metal")).append('\n').toString();
	}

	/** Lazily creates the native state (first bind or frame). False after a failure: the shaders then fall back by themselves. */
	static boolean ready(long ctx) {
		if (state != 0) return true;
		if (failed || ctx == 0) return false;
		try {
			state = WaterNative.create(ctx);
			if (SSR) {
				try {
					long t0 = mcopt.metal.shade.ShadeCompile.now();
					if (SSR_EXACT) WaterNative.setPyr(state, mcopt.metal.shade.ShadeRender.pipeline(library(), "shade_fs_vs", "shade_water_pyr_fs", mcopt.metal.shade.ShadeRender.RG16F,
						mcopt.metal.shade.ShadeRender.BLEND_NONE), mcopt.metal.shade.ShadeRender.pipeline(library(), "shade_fs_vs", "shade_water_pyr2_fs", mcopt.metal.shade.ShadeRender.RG16F,
						mcopt.metal.shade.ShadeRender.BLEND_NONE));
					if (!SSR_EXACT || Boolean.getBoolean("mcopt.shade.water.ssrBoth")) WaterNative.setHz(state, mcopt.metal.shade.ShadeRender.pipeline(library(), "shade_fs_vs", "shade_water_hz_fs", mcopt.metal.shade.ShadeRender.R32F,
						mcopt.metal.shade.ShadeRender.BLEND_NONE));
					mcopt.metal.shade.ShadeCompile.setup("water", t0);
				} catch (Throwable e) {
					System.out.println("[mcopt] shade: water coarse depth failed, SSR finds nothing: " + e);
				}
				if (SSR_EXACT) {
					try {
						WaterNative.setMirror(state, mcopt.metal.shade.ShadeRender.computePipeline(library(), "shade_water_mirror"),
							mcopt.metal.shade.ShadeRender.computePipeline(library(), "shade_water_mirror_close"));
					} catch (Throwable e) {
						System.out.println("[mcopt] shade: water mirror map failed, the surface from below keeps its search: " + e);
					}
				}
			}
			System.out.println("[mcopt] shade: water on (ssr " + SSR + (SSR_EXACT ? " exact" : "") + (SSR_QUAD ? " quad" : "") + ", " + SSR_STEPS + " steps, " + SSR_DIST + " blocks; waves " + WAVES
				+ ", detail " + DETAIL + ", ssr edges " + SSR_EDGE + ", real-time clock " + CLOCK + ", caustics " + CAUSTICS + ", foam " + FOAM + ", glossy " + GLOSSY + ", prev-frame reflections " + SSR_PREV + ", baked waves " + BAKE + ", glint graze " + GLINT_GRAZE + ", edge reflections " + EDGE_REFL + ", reflection history " + RHIST + ", mirror AA " + MIRROR_AA + ", style " + (SMOOTH ? "photon (calm " + CALM + ", ripple " + RIPPLE + ")" : "m21") + ")");
		} catch (Throwable e) {
			failed = true;
			System.out.println("[mcopt] shade: water setup failed, M1 water from now on: " + e);
		}
		return state != 0;
	}

	private static long bakePso, bakeDetailPso, bakeSwellPso, swellTex, library;
	private static boolean bakeFailed, bakedOnce;
	private static int capturesAtBake = -1, swellFrame;
	/** (2.0.1 opt) ShadeResources entry for the baked 256^2 mipmapped sea swell texture (shade_look.metal waterSwell). */
	static final int RES_SWELL = 15;

	/** (WaterWake) the wake sim's current texture, bound at texture(44). */
	static void setWake(long tex) {
		if (state != 0) WaterNative.setWake(state, tex);
	}

	/** How many scene copies so far. Dry translucent draws may skip capture. */
	static int captures() {
		return captures;
	}

	static long passLibrary() {
		return library();
	}

	public static void reload(int steps, boolean quad, int bakeSize, int exactBudget) {
		SSR_STEPS = steps;
		SSR_EXACT_BUDGET = exactBudget;
		SSR_QUAD = quad;
		if (bakeSize == BAKE_SIZE) return;
		BAKE_SIZE = bakeSize;
		bakedOnce = false;
		if (bakePso != 0) mcopt.metal.MetalBridge.release(bakePso);
		bakePso = 0;
		if (library != 0) mcopt.metal.MetalBridge.release(library);
		library = 0;
	}

	private static long library() {
		if (library == 0) library = mcopt.metal.shade.ShadeRender.library(librarySource());
		return library;
	}

	/** The module's own passes' source: prelude + post (shade_fs_vs) + this prelude. */
	public static String librarySource() {
		return mcopt.metal.shade.ShadeRender.prelude() + mcopt.metal.shade.ShadeRender.postSource() + WaterWake.prelude() + prelude();
	}

	/**
	 * Renders this frame's wave field (water.metal shade_water_bake_fs, BAKE_SIZE^2 RGBA16F over a 64-block tile) and its mips,
	 * before the world passes (ShadeFrameUpdater, after the sky LUT). Without it the shaders evaluate the waves per pixel.
	 */
	public static void bake(long ctx, long enc) {
		if (!BAKE || bakeFailed || enc == 0 || !ready(ctx)) return;
		// (2.0.1 opt) keep the last baked waves/swell bound whenever we skip baking (no water last frame, waves=0, devNoBake),
		// so the frame water re-enters view immediately samples valid baked textures and never needs the analytic fallback!
		boolean recent = captures != capturesAtBake;
		capturesAtBake = captures;
		boolean wavesOff = mcopt.metal.shade.ShadeSettings.waves() <= 0f;
		if (bakedOnce && (!recent || wavesOff || Boolean.getBoolean("mcopt.shade.water.devNoBake"))) {
			if (swellTex != 0 && mcopt.metal.shade.ShadeConfig.HDR && mcopt.metal.shade.ShadeRender.ready())
				mcopt.metal.shade.ShadeRender.resource(RES_SWELL, swellTex);
			WaterNative.wavesKeep(state);
			return;
		}
		bakedOnce = true;
		try {
			if (bakePso == 0) {
				long t0 = mcopt.metal.shade.ShadeCompile.now();
				bakePso = mcopt.metal.shade.ShadeRender.pipeline(library(), "shade_fs_vs", "shade_water_bake_fs", mcopt.metal.shade.ShadeRender.RGBA16F,
					mcopt.metal.shade.ShadeRender.BLEND_NONE);
				mcopt.metal.shade.ShadeCompile.setup("water", t0);
			}
			long tex = WaterNative.waves(ctx, state, BAKE_SIZE);
			if (tex == 0) throw new IllegalStateException("Cannot allocate baked waves");
			mcopt.metal.shade.ShadeRender.pass(enc, bakePso, tex, mcopt.metal.shade.ShadeRender.DONT_CARE, null, null, "mcopt shade water: wave bake");
			if (DETAIL) {
				// M2.1: the fine-ripple layer (water.metal shade_water_bake_detail_fs: the same waves, faster), texture(22)
				if (bakeDetailPso == 0) {
					long t0 = mcopt.metal.shade.ShadeCompile.now();
					bakeDetailPso = mcopt.metal.shade.ShadeRender.pipeline(library(), "shade_fs_vs", "shade_water_bake_detail_fs",
						mcopt.metal.shade.ShadeRender.RGBA16F, mcopt.metal.shade.ShadeRender.BLEND_NONE);
					mcopt.metal.shade.ShadeCompile.setup("water", t0);
				}
				long det = WaterNative.wavesDetail(ctx, state, DETAIL_SIZE);
				mcopt.metal.shade.ShadeRender.pass(enc, bakeDetailPso, det, mcopt.metal.shade.ShadeRender.DONT_CARE, null, null, "mcopt shade water: ripple bake");
			}
			boolean wantSwell = SWELL_CODE && mcopt.metal.shade.ShadeConfig.HDR && mcopt.metal.shade.ShadeRender.ready()
				&& !fast() && mcopt.metal.shade.Live.b("mcopt.shade.water.swellBake", true)
				&& mcopt.metal.shade.Live.f("mcopt.shade.water.swell", 1.3f, 0f, 3f) > 0f;
			if (wantSwell) {
				// (2.0.1 opt) sea swell has 23-41 block wavelengths (slowly moving): bake every 2nd frame (~45-60 Hz)
				if (swellTex == 0 || (swellFrame++ & 1) == 0) {
					if (bakeSwellPso == 0) {
						long t0 = mcopt.metal.shade.ShadeCompile.now();
						bakeSwellPso = mcopt.metal.shade.ShadeRender.pipeline(library(), "shade_fs_vs", "shade_water_bake_swell_fs",
							mcopt.metal.shade.ShadeRender.RGBA16F, mcopt.metal.shade.ShadeRender.BLEND_NONE);
						mcopt.metal.shade.ShadeCompile.setup("water", t0);
					}
					swellTex = WaterNative.wavesSwell(ctx, state, 256);
					mcopt.metal.shade.ShadeRender.pass(enc, bakeSwellPso, swellTex, mcopt.metal.shade.ShadeRender.DONT_CARE, null, null, "mcopt shade water: swell bake");
				}
				mcopt.metal.shade.ShadeRender.resource(RES_SWELL, swellTex);
			} else if (swellTex != 0 && mcopt.metal.shade.ShadeConfig.HDR && mcopt.metal.shade.ShadeRender.ready()) {
				mcopt.metal.shade.ShadeRender.resource(RES_SWELL, swellTex);
			}
			WaterNative.wavesDone(enc, state);
		} catch (Throwable e) {
			bakeFailed = true;
			System.out.println("[mcopt] shade: water wave bake failed, per-pixel waves from now on: " + e);
		}
	}

	/** Binds the copies and this frame's parameters into enc's open render encoder (fragment stage). */
	public static void bind(long ctx, long enc) {
		if (ready(ctx)) WaterNative.bind(enc);
	}

	/**
	 * The scene copy at the switch to translucent terrain (enc's open encoder is ended, copied and reopened). True when it
	 * happened. The native reopen hook restores shade globals and the caller restores the frontend bindings.
	 */
	public static boolean capture(long ctx, long enc) {
		if (!ready(ctx) || fastNoCopy()) return false;
		boolean done = WaterNative.capture(enc, state) != 0;
		if (done && captures++ == 0) System.out.println("[mcopt] shade: water scene copy active");
		return done;
	}

	/**
	 * This frame's parameters, before anything draws (ShadeFrameUpdater). still / flow: the water sprites' atlas uv
	 * rectangles (u0, v0, u1, v1; zeros = unknown, the shader then guesses water from the vertex colour like M1);
	 * surfaceY: the water surface above the eye, camera-relative (under water; 0 otherwise); wetness 0..1.
	 */
	/**
	 * (1.2.7 candidate 6, DESIGN.md S6) the swell's strength for Distant Horizons' sea (ShadeLook user2.z; dh_terrain.fs.metal): the near
	 * water's past 120 blocks (swell x the open-water map's outer ring x the wet; the storm factor is applied in the shader), 0 without the
	 * swell's code or with mcopt.shade.dh.waterSwell=0 (live; candidate 5's flat far sea). Written by frame(), read when ShadeLook packs.
	 */
	public static volatile float dhSwell;

	/**
	 * (1.2.9, issue #68: "fps tanks ... even with all shader settings toggled off") The water settings that are off this frame, as
	 * ShadeMsl.WOFF_* bits (ShadeLean.waterOff): the translucent terrain's variant compiles their code out. Each bit only where the
	 * setting's value makes that code a no-op (the image is the same as with the code in).
	 */
	public static int offBits() {
		String u = "mcopt.shade.user.";
		int b = 0;
		boolean refl = mcopt.metal.shade.ShadeSettings.reflect() > 0f;
		if (!refl) b |= ShadeMsl.WOFF_REFL;
		if (!mcopt.metal.shade.ShadeSettings.ssr()) b |= ShadeMsl.WOFF_SSR;
		if (mcopt.metal.shade.Live.f("mcopt.shade.water.swell", 1.3f, 0f, 3f) <= 0f) b |= ShadeMsl.WOFF_SWELL;
		if (!CAUSTICS || mcopt.metal.shade.Live.f(u + "caustics", 1f, 0f, 2f) <= 0f) b |= ShadeMsl.WOFF_CAUSTICS;
		if (mcopt.metal.shade.Live.f(u + "foam", 1f, 0f, 3f) <= 0f) b |= ShadeMsl.WOFF_FOAM;
		if (!ShadeWaterPano.on() || mcopt.metal.shade.Live.f("mcopt.shade.water.reflPano", 1f, 0f, 1f) <= 0f) b |= ShadeMsl.WOFF_PANO;
		if (shadowSoft() <= 0f) b |= ShadeMsl.WOFF_WSHADOW;
		if (!RTR || mcopt.metal.shade.Live.f("mcopt.shade.water.reflTemporal", 0.8f, 0f, 0.95f) <= 0f) b |= ShadeMsl.WOFF_RTR;
		if (mcopt.metal.shade.Live.f(u + "glint", 1f, 0f, 3f) <= 0f) b |= ShadeMsl.WOFF_GLINT;
		if (medium()) b |= ShadeMsl.WOFF_SSR | ShadeMsl.WOFF_PANO;
		if (fast()) b |= ShadeMsl.WOFF_FAST | ShadeMsl.WOFF_SSR | ShadeMsl.WOFF_PANO | ShadeMsl.WOFF_RTR | ShadeMsl.WOFF_SWELL | ShadeMsl.WOFF_FOAM
			| ShadeMsl.WOFF_WSHADOW;
		return b;
	}

	/** How fast a current carries its waves downstream (blocks/s): 1.40625 x 4096 s = 5760 blocks = 90 wave tiles. */
	static final float FLOW_SPEED = 1.40625f;

	/**
	 * (2026-12-10) mcopt.shade.water.flowWrap (live, seconds, 8): how long a current's waves drift downstream before they start
	 * over, rounded to a power of two so the water clock's 4096 s wrap ends a period. 0 = the drift over the whole clock, as
	 * before: water.metal reads the waves at xz - flowDir x drift, and flowDir's rounding (~1e-3 rad from one 2x2 quad to the
	 * next) grew with the drift, so after half an hour of play a current's ripples, and what they refract and mirror, were noise.
	 */
	static float flowWrap() {
		float s = mcopt.metal.shade.Live.f("mcopt.shade.water.flowWrap", 8f, 0f, 4096f);
		return s < 1f ? 0f : (float) Math.scalb(1.0, Math.round((float) (Math.log(s) / Math.log(2))));
	}

	/**
	 * (2026-12-25) mcopt.shade.water.ssrBelow (live, 32, 0..64): the water below mirrored in the surface seen from under it, at most
	 * so many samples per pixel in its short search (water.metal shadeSsrBelow; never under 4). 0 = the exact march, as before. The exact march only (ssrExact).
	 */
	static int ssrBelow() {
		return Math.clamp(mcopt.metal.shade.Live.i("mcopt.shade.water.ssrBelow", 32), 0, 64);
	}

	/**
	 * (2026-12-25) mcopt.shade.water.mirror (live, 1): the surface seen from below mirrors the water under it as the plane it is;
	 * 0 = by the short search ({@link #ssrBelow}, whose 0, the exact march, switches this off too).
	 * Each frame the depth copy's pixels are projected to where their images fall on screen (water.metal shade_water_mirror, mcwater.m),
	 * and a water pixel reads its hit there (shadeWaterMirror) where the search ({@link #ssrBelow}) looked along the reflected ray. The
	 * search stays for water at another level than the one over the camera. The part of a reflected ray past the picture's
	 * sides or top is tested against the edge's pixels row by row (shadeMirrorEdge). Dev: 2 the search's pixels in magenta and the
	 * edge's in cyan; to price the parts: 3 no reflection from below, 4 the same with the map made, 5 the map read without the walk
	 * along the ray, 6 nothing past the picture's edge. The exact march only (ssrExact).
	 */
	static int mirror() {
		return ssrBelow() == 0 ? 0 : Math.clamp(mcopt.metal.shade.Live.i("mcopt.shade.water.mirror", 1), 0, 6);
	}

	/**
	 * (2026-12-10) ShadeWaterParams.drift (bytes 160-175), worked out once a frame so the shader pays per pixel what the old drift
	 * did: x how far the waves shown have drifted (blocks, water.metal multiplies by flowDir), y how much further on the next
	 * period's start sits (blocks), z / w the weights of the two (w > 0 only while the next period fades in, over the last
	 * mcopt.shade.water.flowFade of a period: live, 0.25). The weights keep one wave field's spread: two unrelated zero-mean
	 * fields add in quadrature. The fade starts at flowWrap x (1 - flowFade) x 1.40625 blocks (8.4 by default).
	 * The outgoing layer keeps moving up to flowWrap x 1.40625 blocks (11.25 by default) as its weight falls to zero.
	 * A glow squid seen through a pool fed by a fall, at each period's worst moment: 4.9 blocks crisp, 9.8 a few dots on the
	 * brightest edges, 19.7 and 39.4 more.
	 */
	static void drift(ByteBuffer p, float waterTime) {
		float period = flowWrap();
		if (period <= 0f) { // as before: the water clock times the speed, the product water.metal used to take per pixel
			p.putFloat(160, waterTime * FLOW_SPEED).putFloat(164, 0f).putFloat(168, 1f).putFloat(172, 0f);
			return;
		}
		double fade = mcopt.metal.shade.Live.f("mcopt.shade.water.flowFade", 0.25f, 0.05f, 1f);
		double tau = waterTime - period * Math.floor(waterTime / period);
		double e = Math.clamp((tau - period * (1.0 - fade)) / (period * fade), 0.0, 1.0);
		double next = e * e * (3.0 - 2.0 * e), shown = 1.0 - next, k = 1.0 / Math.sqrt(shown * shown + next * next);
		p.putFloat(160, (float) (tau * FLOW_SPEED)).putFloat(164, period * FLOW_SPEED).putFloat(168, (float) (shown * k)).putFloat(172, (float) (next * k));
	}

	public static void frame(long ctx, float[] still, float[] flow, float surfaceY, float wetness, float waterTime) {
		if (!ready(ctx)) return;
		dhSwell = swellCompiled() && mcopt.metal.shade.Live.f("mcopt.shade.dh.waterSwell", 1f, 0f, 1f) > 0.5f
			? mcopt.metal.shade.Live.f("mcopt.shade.water.swell", 1.3f, 0f, 3f) * (openFar < 0f ? 1f : openFar) * (1f + 0.8f * wetness) : 0f;
		ByteBuffer p = PARAMS;
		for (int i = 0; i < 4; i++) p.putFloat(i * 4, still[i]);
		for (int i = 0; i < 4; i++) p.putFloat(16 + i * 4, flow[i]);
		// (state.x: the copies' validity, set natively; from Java the pricing flags, mcwater.m WaterState.dev: 1 no depth pyramid)
		p.putFloat(32, Boolean.getBoolean("mcopt.shade.water.devNoPyr") ? 1f : 0f).putFloat(36, surfaceY).putFloat(40, wetness).putFloat(44, 0f);
		// (1.1) waves, reflections and screen reflections on/off from the settings screen (ShadeSettings, live), mcopt.shade.ssrDist live,
		// w the caustics' strength (user.caustics, 0..2; 0 = none; only with the module's code built in, mcopt.shade.caustics at startup)
		float ssrDist = Math.clamp(mcopt.metal.shade.Live.f("mcopt.shade.ssrDist", SSR_DIST), 8f, 1024f);
		boolean fast = fast(), noSsr = fast || medium(); // (1.2.9 Fast water: its uniforms off too, for the frames before its variant is ready; no pyramid then)
		p.putFloat(48, mcopt.metal.shade.ShadeSettings.waves()).putFloat(52, mcopt.metal.shade.ShadeSettings.ssr() && !noSsr ? ssrDist : 0f)
			.putFloat(56, mcopt.metal.shade.ShadeSettings.reflect())
			.putFloat(60, CAUSTICS ? mcopt.metal.shade.Live.f("mcopt.shade.user.caustics", 1f, 0f, 2f) : 0f);
		// (2026-11-02, water round 1) swell (64), swell2 (80), swell3 (96): water.metal ShadeWaterParams. The calm of the long waves and the
		// ripples' strength in clear weather (style photon), read every frame since round 1 (they were startup defines: now A/B-able in session)
		// the swell (mcopt.shade.water.swell 0..3, 0 = none: the look before it): its strength, its masking k (.swellMask), the light through
		// its crests at golden hour (.swellGlow 0..4, 0 = none), its share in the Fresnel (.swellFresnel, 1 physical, 0 = the cosine without it)
		p.putFloat(64, fast ? 0f : mcopt.metal.shade.Live.f("mcopt.shade.water.swell", 1.3f, 0f, 3f)).putFloat(68, mcopt.metal.shade.Live.f("mcopt.shade.water.swellMask", 0.45f, 0f, 1f))
			.putFloat(72, mcopt.metal.shade.Live.f("mcopt.shade.water.swellGlow", 0.5f, 0f, 4f))
			.putFloat(76, mcopt.metal.shade.Live.f("mcopt.shade.water.swellFresnel", 1f, 0f, 1f));
		// (candidate 7) the mirrored images' calm (.mirrorCalm 0.05..1: how far their normal is pulled toward the face's; 0.55 = before;
		// 0.75 with reflTemporal 0.8: at Gael's pond, frozen waves, pixels flickering again and again walking 21 -> 9 %, running 32 -> 17 %,
		// jumping 30 -> 16 %; 0.9 measured the same and smooths the reflections more)
		p.putFloat(80, openFar).putFloat(84, mcopt.metal.shade.Live.f("mcopt.shade.water.mirrorCalm", 0.75f, 0.05f, 1f)).putFloat(88, mcopt.metal.shade.Live.f("mcopt.shade.water.calm", CALM, 0.05f, 2f))
			.putFloat(92, mcopt.metal.shade.Live.f("mcopt.shade.water.ripple", RIPPLE, 0f, 3f));
		// the swell's share in the mirrored images' direction (.swellRefl: 0.45 = the ripples' share, 1 = all of it; STUDY item 2)
		// and the glint's glitter (.glitter 0..3, 0 = none; STUDY item 3). 1.2.7 candidate 5 (Gael, 2026-11-03: "los reflejos se
		// cortan de repente"): 1 -> 0.45. All of the swell tilted the mirrored rays by up to ~12 degrees: shores and trees mirrored
		// far from where they stand, cut into slivers and doubled lines; at the ripples' share the images stay whole and wavy
		p.putFloat(96, mcopt.metal.shade.Live.f("mcopt.shade.water.swellRefl", 0.45f, 0f, 1f))
			// (candidate 5, Gael's Photon references: the sun's road a narrow column of separate dashes) the glitter 1 -> 1.5 and the glint's
			// base roughness factor (.glintSharp 0.1..2; 1 = candidate 4's broad ribbon; 0.3: A/B at sunrise and sunset over the sea,
			// work/notes/2026-11-03 ps-k2, against 0.5 and 0.2)
			.putFloat(100, mcopt.metal.shade.Live.f("mcopt.shade.water.glitter", 1.5f, 0f, 3f))
			.putFloat(104, mcopt.metal.shade.Live.f("mcopt.shade.water.glintSharp", 0.3f, 0.1f, 2f))
			// (candidate 7) the mirrored image's temporal reprojection: its weight x the Fresnel (.reflTemporal 0..0.95; 0 = candidate 6;
			// water.metal SHADE_WATER_RTR, Gael's flicker on the water while moving)
			.putFloat(108, RTR && !fast ? mcopt.metal.shade.Live.f("mcopt.shade.water.reflTemporal", 0.8f, 0f, 0.95f) : 0f);
		// (2026-11-06) the reflection's own history (water.metal SHADE_WATER_RHIST): x its weight (0 = no read, no write), w the clamp
		// box's scale (> 0 tells mcwater.m the code is compiled in: it binds texture(29)/(30) then); y and z (valid, tag) are mcwater.m's
		p.putFloat(112, RHIST ? mcopt.metal.shade.Live.f("mcopt.shade.water.reflHistK", 0.85f, 0f, 0.97f) : 0f).putFloat(116, 0f).putFloat(120, 0f)
			.putFloat(124, RHIST ? Math.max(mcopt.metal.shade.Live.f("mcopt.shade.water.reflHistBox", 1f, 0f, 16f), 0.001f) : 0f);
		// (2026-11-06) the ripple-aware mirror normal's strength (water.metal SHADE_WATER_MIRROR_AA; 0 = none)
		p.putFloat(128, MIRROR_AA ? mcopt.metal.shade.Live.f("mcopt.shade.water.mirrorAAStrength", 1f, 0f, 4f) : 0f)
			// (candidate 8) the mirrored image read over each pixel's footprint (water.metal shadeWaterPrevTaps; 0 = one tap, as before)
			.putFloat(132, mcopt.metal.shade.Live.f("mcopt.shade.water.reflFilter", 1f, 0f, 2f))
			// (candidate 8) the panorama's share in what mirrors past the screen's sides (0 while it holds nothing)
			// (mcopt.shade.water.reflTop, live, true: + 2 = past the top of the screen too, for a shore above the view when looking down)
			.putFloat(136, panoShare())
			// (1.2.8) the bright lines' gain in the caustics seen from above the water (water.metal shadeWaterAbove; 1 = 1.2.7's)
			.putFloat(140, mcopt.metal.shade.Live.f("mcopt.shade.water.causticGain", CAUSTIC_GAIN, 0f, 8f));
		// (1.2.9 far water) far: D and its band (0 = off: no fade in the near draw; OwnTerrain draws no far part)
		float far = FAR_CODE ? mcopt.metal.shade.terrain.ShadeTerrain.waterFar() : 0f;
		p.putFloat(144, far).putFloat(148, far > 0f ? Math.clamp(mcopt.metal.shade.Live.f("mcopt.shade.water.farBand", 24f), 1f, far - 1f) : 0f)
			.putFloat(152, Math.clamp(Integer.getInteger("mcopt.shade.water.devSsr", 0), 0, 7) + 8 * ssrBelow() + 4096 * mirror() + starReflCode() / 256f).putFloat(156, 0f); // (z: SSR flags, samples, mirror mode and fractional star code; w: mcwater.m)
		drift(p, waterTime); // (2026-12-10) a current's drift
		WaterWake.params(p, 176); // (WaterWake) the player's wake
		WaterNative.params(state, MemoryUtil.memAddress(p));
	}
}
