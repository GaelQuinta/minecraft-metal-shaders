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
import mcopt.metal.shade.ShadeMsl;
import mcopt.metal.shade.ShadeFrame;
import mcopt.metal.shade.ShadeLook;
import mcopt.metal.shade.ShadePost;
import mcopt.metal.shade.ShadeRobust;
import mcopt.metal.shade.ShadeSettings;
import mcopt.metal.shade.clouds.ShadeClouds;
import org.lwjgl.system.MemoryStack;
import org.lwjgl.system.MemoryUtil;

/**
 * Cloudlike fog (resources/mcopt/shade/fog.metal, native/mc_fog.m): a volumetric medium from the camera to the render
 * distance built out of the CUMULUS PIPELINE ITSELF. The density is clouds.metal's cloudDensity - the weather map's cells
 * with their `core` falloff, the egg-shaped vertical profile, the billow and detail erosion weighted by how thin the medium
 * is, the edge sharpening with height - moved from the sky's cloud slab to a band over the valleys. The light is the cloud
 * module's scattering model: multiple-scattering octaves of a forward lobe, the powder term, the sky's diffuse fill. Its
 * extinction multiplies the scene, so it restricts vision the way the clouds do.
 *
 * <p>That reuse is the point. Two earlier attempts hand-rolled a density that merely resembled cloud (noise eroded by a
 * height profile) and both read as haze, because the cloud look is not "noise in the air" - it is that specific
 * construction, and in particular the weather map's cells, which are what give a cloud an EDGE. Noise alone cannot make an
 * edge. The one thing that had to change is the map's frequency: its cells are ~250 blocks wide, so across a fog band it is
 * a constant; sampled at 8x (mcopt.shade.fog.weatherScale) they are ~31 blocks and a valley holds a few distinct banks.
 *
 * <p>Runs as a before-tonemap hook at {@link #HOOK_ORDER}: the world has drawn into the HDR target, the depth still holds
 * the level, and the look is packed (so the sun and ambient colours are this frame's graded ones). The composite applies
 * {@code scene * T + S} in place to the HDR world target, which is exactly what the VL fold does later to the same target;
 * the two therefore compose in either order and the final pass grades one already-fogged scene. That is why this module
 * needs no slot in {@link ShadePost#setVolumetric}.
 *
 * <p>Both density textures come from the cloud module ({@link ShadeClouds#weather()} and {@link ShadeClouds#noise()}), so
 * without the clouds there is no field to march: the fog stays idle and logs why, and the analytic haze keeps the distance.
 *
 * <p>Render thread only. {@link #frame(ShadeFrame, ShadeLook)} is called once per level frame to register the hook and to
 * publish whether this frame's fog owns the distance (ShadeLook asks so it can scale its own haze down).
 */
public final class ShadeFog {
	/** After the clouds' over-composite (80), before the volumetric light's fold (100). */
	public static final int HOOK_ORDER = 90;
	private static final int ERR = 2048;

	private static long state;
	private static boolean failed, logged, hooked;
	private static final ByteBuffer PARAMS = MemoryUtil.memAlloc(FogParams.SIZE).order(ByteOrder.nativeOrder());
	private static int frame;
	private static double lastX, lastY, lastZ;
	private static boolean hasPrevious;
	/**
	 * The band the march is given (absolute y of its floor and its thickness) and the eye's y: read live once per frame, used by
	 * beforeTonemap() to pack and by weight() for its proximity term. They live here rather than in the pass because weight() has
	 * to answer on a frame with no pass at all (the fog burnt off), and the band is the same slab either way.
	 */
	private static float bandFloor, bandLid;
	private static float eyeY;
	/**
	 * The module is the fog this frame: it is on, the overworld is being shaded and there is a density field to march. Set in
	 * frame() once every guard has passed, INDEPENDENT of how thick the medium happens to be, and that is deliberate: the
	 * analytic haze must not come back the moment the march's own density dips. Before this, weight() followed sigma, so a low
	 * sigma (or the morning burn-off finishing) handed the distance back to a Rayleigh haze that had been off for hours - the
	 * fog vanished and a haze nobody had been seeing appeared in its place. Two fogs, alternating.
	 */
	private static boolean owns;

	private ShadeFog() {
	}

	/** Whether the module is on at all (startup). */
	public static boolean on() {
		return FogConfig.ENABLED;
	}

	/**
	 * How far this frame the fog module owns the distance, 0..1, for ShadeLook's analytic haze to stand down by. 0 whenever the
	 * module is not the fog (off, not the overworld, no clouds to shape it, the game's own fog in force): then the analytic haze
	 * is exactly as it was before the module existed.
	 *
	 * <p>It no longer follows the march's density. That was right while both systems shared the distance and a hard flip would
	 * have popped between them, but it also meant a thin bank - or a fog that had burnt off - handed the distance back to a
	 * haze that had been invisible for hours, so the fog disappeared and a veil appeared in its place. Now the module either
	 * owns the distance or it does not.
	 *
	 * <p>The one term left is geometric: the march only covers ONE SLAB of air, so it can only fog what it can see. From 100
	 * blocks above the deck it tints the band below and nothing else, and the far field would be clear; from well below the
	 * floor it is the same. So the ownership fades out as the camera leaves the band (24 blocks above its top, 16 below its
	 * floor) and the analytic haze takes the distance back smoothly rather than in one step. mcopt.shade.fog.hazeResidual
	 * (ShadeLook.pack) is the player's share of both behaviours.
	 */
	public static float weight() {
		// Classic: the analytic haze is the fog, so it stands UP (weight 0 lets it fog the distance). Off: nothing fogs.
		// The mode is read LIVE, not from a field set in frame(): weight() is called from ShadeLook.pack, which runs BEFORE
		// frame() in the same frame, so a cached mode would be a frame behind - and the mode is the one thing the player
		// changes at any moment from the settings screen. (ShadeSettings.sync() runs earlier still, in ShadeLook.update, so
		// the value is this frame's.)
		if (!owns || ShadeSettings.fog() != ShadeSettings.FOG_VOLUMETRIC) return 0f;
		float y = eyeY, top = bandFloor + bandLid;
		return y > top ? 1f - Math.clamp((y - top) / 24f, 0f, 1f)
			: y < bandFloor ? 1f - Math.clamp((bandFloor - y) / 16f, 0f, 1f) : 1f;
	}

	/**
	 * Once per level frame, after the look is packed: registers the before-tonemap hook (which does the work) and recomputes
	 * whether the fog can run at all this frame. Nothing here encodes anything.
	 */
	public static void frame(ShadeFrame f, ShadeLook look) {
		owns = false;
		// weight()'s inputs, read here so a frame with no pass still has this frame's band and eye height (frame() runs after
		// ShadeLook.pack has already asked, so these are one frame behind: invisible on a fade measured in tens of blocks).
		eyeY = (float) f.cameraY;
		bandFloor = ShadeLook.SEA + FogDefaults.live("base");
		bandLid = FogDefaults.live("lid");
		// Every early return below used to be silent. The module shipped default-off and returned on the first line for three
		// rounds of "it still looks like haze" with nothing in the log to say so, so each reason now names itself once.
		if (!FogConfig.ENABLED) {
			why("mcopt.shade.fog is off" + (mcopt.metal.shade.ShadeConfig.HDR ? "" : " (or this build has no HDR: the fog composites into the HDR target)"));
			return;
		}
		if (failed) {
			why("it failed to set up earlier; the analytic haze keeps the distance");
			return;
		}
		if (!ShadePost.active()) {
			why("the post chain is not active this frame");
			return;
		}
		if (f.dimension != ShadeFrame.DIM_OVERWORLD) {
			why("dimension " + f.dimension + " is not the overworld");
			return;
		}
		if (f.underwater) {
			why("the camera is underwater");
			return;
		}
		// the game's fog wins (lava, powder snow, blindness, darkness): the fog colour already owns the image
		if (f.fogColor[3] > 0.5f) {
			why("the game's own fog is in force this frame (lava, powder snow, blindness, darkness...)");
			return;
		}
		// no density field to march: both textures come from the cloud module, so without it there is nothing to shape the fog
		long n = ShadeClouds.noise(), w = ShadeClouds.weather();
		if (n == 0 || w == 0) {
			why("the clouds are not running, so there is no weather map or 3D noise to shape the fog"
				+ (ShadeClouds.ON ? "" : ": mcopt.shade.clouds is off"));
			return;
		}
		if (!hooked) {
			hooked = true;
			ShadePost.addBeforeTonemap(HOOK_ORDER, ShadeFog::beforeTonemap);
		}
		// Every guard passed: the module is the fog from here on, whatever it does with the density later this frame. This is
		// what keeps the analytic haze down for the whole fog - not just while the march happens to be thick (weight()).
		owns = true;
	}

	/** Logs one reason the fog is not drawing, once each: three rounds of a silent early return was three too many. */
	private static void why(String reason) {
		if (reasons.add(reason)) System.out.println("[mcopt] shade: cloudlike fog idle: " + reason);
	}

	private static final java.util.Set<String> reasons = java.util.concurrent.ConcurrentHashMap.newKeySet();

	private static void beforeTonemap(ShadePost.Context c) {
		// frame() decides whether the module is the fog this frame, and it is the one that knows why not: the game's own fog
		// (lava, powder snow, blindness, darkness), another dimension, the post chain off. The hook, though, is registered once
		// and then runs EVERY frame, so without this line the guards in frame() only stopped weight() - leaving the pass itself
		// to run in lava: the medium composited on top of the lava fog, with the analytic haze back on as well (weight() 0), two
		// fog systems at once. The checks below are what the hook itself still needs (its context, this frame's textures); the
		// reasons frame() refuses are its own.
		if (!owns) return;
		// Classic and off run no pass: classic is the analytic haze's job (weight() 0 lets it fog the distance), off is nobody's.
		// The march's state is left alone, so switching back to volumetric is instant (the pipelines exist already).
		if (ShadeSettings.fog() != ShadeSettings.FOG_VOLUMETRIC) return;
		if (failed || c.scene() == 0 || c.depth() == 0) return;
		ShadeFrame f = c.frame();
		ShadeLook look = c.look();
		if (look == null || f.dimension != ShadeFrame.DIM_OVERWORLD) return;
		if (look.dhBeforeFog) {
			hasPrevious = false;
			return;
		}
		long noise = ShadeClouds.noise();
		long weather = ShadeClouds.weather();
		if (noise == 0 || weather == 0) return;
		try {
			// Thick valley fog: T ~ 0.05 at 40 blocks through a fully dense bank. The player's haze setting scales it, so
			// setting fog to 0 in the options genuinely turns this off (and says so, below, rather than going quiet).
			float baseSigma = FogDefaults.live("sigma") * ShadeSettings.haze();
			if (baseSigma <= 0f) {
				why("the player's fog/haze setting is 0, which scales the density to nothing");
				return;
			}
			// (the morning burn-off) ShadeLook.fogBurn: 1 from dusk through the early morning, down to 0 as the sun climbs. It is
			// applied to the THREE terms that make a bank a bank, in the order a real one goes: the weather map's coverage first
			// (the banks lose area and break into separate wisps: this is what makes them SMALLER rather than merely fainter),
			// then the erosion (the tops fray as they thin), and only then the density (what is left stops being visible). Rain
			// already damps the whole curve in ShadeLook. At 0 there is no fog at all this hour: no pass is encoded this frame and
			// none of the distance is fogged, which is the point - the analytic haze does NOT come back (weight() reports the
			// module as owning the distance for as long as it is the fog, not for as long as the medium is thick).
			float burn = Math.clamp(look.fogBurn, 0f, 1f);
			// The density is the LAST thing to go (smoothstep(0, 0.45, burn): still whole at half burn, gone in the final
			// quarter). Multiplying it by the fall in area as well would thin the banks and shrink them at the same time and the
			// burn would read as a fade instead of as banks breaking up.
			float densityFall = Math.clamp(burn / 0.45f, 0f, 1f);
			densityFall = densityFall * densityFall * (3f - 2f * densityFall);
			float sigma = baseSigma * densityFall;
			if (sigma < 1e-4f) return;
			if (state == 0 && !init(c.encoder())) return;
			double dx = f.cameraX - lastX, dy = f.cameraY - lastY, dz = f.cameraZ - lastZ;
			boolean reset = !hasPrevious || dx * dx + dy * dy + dz * dz > 64.0 * 64.0;
			lastX = f.cameraX;
			lastY = f.cameraY;
			lastZ = f.cameraZ;
			hasPrevious = true;
			float marchEnd = FogConfig.dist(f.fogRenderEnd);
			// The band's floor and thickness are bandFloor / bandLid, read in frame(): the floor sits ON the water, not under it.
			// It defaulted to SEA - 4 (y 59), four blocks below sea level 63, so the densest part of every bank - the flat base
			// is at the floor - rendered inside the water column, and looking at a river or a lake you saw fog filling the
			// water. SEA + 1 (y 64) puts the flat base just above the surface, which is where valley fog actually forms.
			// (ShadeLook.MIST_BASE, the analytic mist layer's offset, is +4 for the same reason: mist gathers above the water.)
			// The lid is the band's height: a fog deck, not a cloud column. The banks are flat because the cloud type below is
			// low; the lid is what bounds them, and the tallest cores rise toward it.
			// The band has an ALTITUDE OF ITS OWN (bandFloor .. bandFloor + bandLid, the same for every pixel and every ray), so
			// there is deliberately no test on the camera's y here. This used to skip the whole frame when the camera was below
			// the floor, which existed only to stop the old ground-anchored band - one stacked on each pixel's surface - from
			// filling the water column. With a world-anchored slab the march's own clip decides what a ray crosses: above the
			// band you look down into it, inside it you are in the fog, below it you see the layer overhead, and none of that
			// is a special case. (Diving under a lake now shows the layer above the surface rather than the water filling with
			// fog, because the march still starts at the water's depth and the band is above it.)
			float tNear = FogDefaults.live("near");
			// the banks' size: 8 x the weather map's frequency turns its ~250-block cells into ~31-block ones
			float weatherK = FogDefaults.live("weatherScale");
			float billowK = FogDefaults.live("billowScale");
			// the wisps: how hard the billows and the fine layer eat into the thin edges (the crowns)
			float erosion = FogDefaults.live("erosion");
			float detailErosion = FogDefaults.live("wisps");
			// how much of the landscape holds a bank. 0.72 (was 0.55) so the medium is the common case in a valley rather than
			// an occasional weather event: at 0.55 more than a third of the map was below the threshold everywhere, which is
			// what "I barely see it" was.
			float coverage = FogDefaults.live("coverage");
			// (the morning burn-off, part 1) THE BANKS SHRINK. Coverage is what decides which of the weather map's cells hold a
			// bank at all, so lowering it leaves only the strongest cells with one: the sheet breaks into a few separate wisps
			// and then into none. That is the order a real bank goes - it loses AREA before it loses density, because a small
			// patch of fog is still opaque where you look through it. The 1.5 power holds the fog whole through the first third
			// of the burn and does most of its work in the last, so the shrivelling reads as happening late and quickly.
			float shrink = (float) Math.pow(burn, 1.5);
			coverage *= shrink;
			// (the burn-off, part 2) AND THEIR EDGES FRAY: the billow and detail erosion climb toward their maximum as the
			// coverage falls, so what is left is torn into tongues rather than merely being a smaller copy of the bank.
			erosion = Math.min(1f, erosion * (1f + 0.5f * (1f - burn)));
			detailErosion = Math.min(1f, detailErosion * (1f + 0.5f * (1f - burn)));
			// The hollows' gain still comes from the depth probe: a floor sitting below its surroundings gathers up to twice
			// as much. The daylight gate below is what keeps it out of caves (a cave's sky light at the eye is ~0) while a
			// valley in the open stays full. 0 disables the test.
			float daylightMin = FogDefaults.live("daylight");
			float valleyRadius = FogDefaults.live("valleyRadius");
			// the cloud type: 0 = flat deck (a fog bank), 1 = towering. Low, so the banks are flat and only their cores stand.
			float type = FogDefaults.live("type");
			float edgeExp = FogDefaults.live("edge");
			float detailK = FogDefaults.live("detailScale");
			float hist = FogDefaults.live("blend");
			// (fantasy style, magic) The blue motes: points of light INSIDE the medium, so the march finds them and their
			// light is scattered by the fog around them and dimmed by the fog in front of them. 0 (another style, or the
			// knob at 0): the march skips the test with one compare, so the other styles' image is unchanged to the bit.
			float motes = mcopt.metal.shade.Fantasy.magic("motes", 0f);
			int lw = c.width(), lh = c.height();
			if (lw <= 0 || lh <= 0) return;
			int fw = Math.max(1, Math.round(lw * FogConfig.scale())), fh = Math.max(1, Math.round(lh * FogConfig.scale()));
			float jitter = (float) ((frame * 0.6180339887) % 1.0);
			FogParams.pack(PARAMS, fw, fh, lw, lh, f, sigma, marchEnd, bandFloor, bandLid, tNear, edgeExp, weatherK, billowK, erosion, coverage,
				type, detailK, detailErosion, f.skyTime, f.exposure, hist, reset, frame, jitter, daylightMin, valleyRadius, motes);
			try (MemoryStack stack = MemoryStack.stackPush()) {
				long err = stack.ncalloc(1, ERR, 1);
				int r = FogNative.render(c.enc(), state, c.scene(), c.depth(), noise, weather, MemoryUtil.memAddress(PARAMS), FogParams.SIZE, fw,
					fh, lw, lh, reset ? 1 : 0, err, ERR);
				if (r != 0) throw new IllegalStateException("fog: " + MemoryUtil.memUTF8(err));
			}
			frame++;
			if (!logged) {
				logged = true;
				System.out.println("[mcopt] shade: cloudlike fog " + fw + "x" + fh + " of " + lw + "x" + lh + " (" + FogConfig.describe() + ")");
			}
		} catch (Throwable t) {
			failed = true;
			System.out.println("[mcopt] shade: cloudlike fog failed, the analytic haze keeps the distance: " + t);
			t.printStackTrace();
		}
	}

	private static boolean init(Object encoder) {
		ByteBuffer src = MemoryUtil.memUTF8(ShadeMsl.prelude() + "\n" + ShadeMsl.resource("fog.metal"));
		try (MemoryStack stack = MemoryStack.stackPush()) {
			long err = stack.nmalloc(1, ERR);
			MemoryUtil.memPutByte(err, (byte) 0);
			long t0 = mcopt.metal.shade.ShadeCompile.now();
			long s = ShadeRobust.failCompile("fog") ? 0
				: FogNative.create(mcopt.metal.MetalBridge.ctx(encoder), MemoryUtil.memAddress(src), err, ERR);
			mcopt.metal.shade.ShadeCompile.setup("cloudlike fog", t0);
			if (s == 0) {
				failed = true;
				System.out.println("[mcopt] shade: cloudlike fog setup failed, the analytic haze keeps the distance: " + MemoryUtil.memUTF8(err));
				return false;
			}
			state = s;
			return true;
		} finally {
			MemoryUtil.memFree(src);
		}
	}
}
