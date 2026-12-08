// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.shade;

import java.nio.ByteBuffer;
import net.minecraft.world.level.block.Block;
import net.minecraft.world.level.block.Blocks;

/**
 * A test switch, off by default: the traced environment of the Nether (mcopt.shade.ptgi.test.dimensions,
 * docs/dev/PTGI_ISOLATION.md). What the trace does outside the Overworld follows what the raster draws there (ShadeDims):
 * <ul>
 * <li>Overworld sky box: nothing changes.</li>
 * <li>The End sky box: nothing changes. The trace already replaces the End's ambient with its dim two-hemisphere sky and
 * bounces ShadeDims' key light, whose direct light (shadowed) the raster draws; there is no moon.</li>
 * <li>Any other sky box (the Nether, and modded dimensions ShadeDims lights as it lights the Nether): the trace gets no sun,
 * moon or sky ray as before, and now owns ShadeDims' ambient, which the raster leaves out (giControl.z 2,
 * shade_dims.metal): half of it as an unoccluded floor and half from a glowing haze along its rays (sky.w 2, ptgi.metal
 * GI_DIMENSIONS, function constant 59), shaped by direction so an open face receives what the raster gave it. The ambient
 * is ShadeDims' own (ambientGround: the biome palette, the player's Nether light), so the look stays the mod's; the trace
 * adds occlusion, depth and colour bleed. Before, the raster's flat ambient stayed and the trace added only placed lights.</li>
 * </ul>
 * Not with the deep-bounce cache (mcopt.shade.ptgi.diffuseReuse), whose cached paths carry no haze: there the switch does
 * nothing. Under the switch the GI scene also gives end portals and end gateways a colour (the mod's coloured-light table
 * has no entry for them; the gateway takes its purple class's colour, the portal a teal of its own), unless
 * mcopt.shade.ptgi.test.look.lamps colours every placed light by that table. Render thread only.
 */
public final class GiDimensions {
	public static final String KEY = "mcopt.shade.ptgi.test.dimensions";
	// The mod's coloured-light table (colorlight.metal) leaves these to its torch class by default, which in the trace means the
	// texture's colour or a warm default. End rods keep that (the torch colour the table means for them); end gateways take its
	// purple class (ColorLights' value, as nether portals), end portals a teal of their own (linear, peak 1).
	private static final float[] END_PORTAL = {.389f, 1f, .926f}, END_GATEWAY = {.682f, .423f, 1f};
	private static boolean lights;

	private GiDimensions() {
	}

	/** True while the switch is on, read once a frame by ShadeChunkGi, which recaptures the scene when it changes. */
	static boolean lights() {
		return lights;
	}

	/** Reads the switch for the scene capture; true when it changed since the last frame. */
	static boolean updateLights() {
		boolean on = Live.b(KEY, false);
		boolean changed = on != lights;
		lights = on;
		return changed;
	}

	/** The colour of a placed light the GI palette leaves to its texture, or null. */
	static float[] emitterColor(Block block) {
		if (!lights) return null;
		return block == Blocks.END_PORTAL ? END_PORTAL : block == Blocks.END_GATEWAY ? END_GATEWAY : null;
	}

	/**
	 * True while the trace owns the Nether's ambient this frame: the switch is on, the dimension is lit as the Nether by
	 * ShadeDims (not its vanilla-light variant), the deep-bounce cache is off, and placed light is traced, so the raster's
	 * terrain and entities pass their dimension ambient to the GI as replaced light. ShadePixelGi.prepare (giControl.z) and apply decide alike.
	 */
	static boolean ownsAmbient() {
		ShadeFrame frame = ShadeFrameUpdater.FRAME;
		return frame.dimension == ShadeFrame.DIM_NETHER && Live.b(KEY, false) && Live.b("mcopt.shade.ptgi.blockLights", true)
			&& !Live.b(ShadePathGi.DEEP_BOUNCES, false)
			&& mcopt.metal.shade.dims.ShadeDims.ownsFog(ShadeFrame.DIM_NETHER) && !mcopt.metal.shade.dims.ShadeDims.netherVanillaLight();
	}

	/**
	 * After ShadePixelGi wrote the sun (288), sky (304) and End flag (316) of GiPixelParams p: in the Nether, while the
	 * trace owns its ambient, that ambient as sky.rgb with sky.w 2 and no sun. Every other frame is left as it is, bit for bit.
	 */
	static void apply(ByteBuffer p, ShadeFrame frame) {
		if (!ownsAmbient()) return;
		for (int k = 0; k < 3; k++) p.putFloat(288 + k*4, 0f).putFloat(304 + k*4, frame.sky.ambientGround[k]);
		p.putFloat(316, 2);
	}
}
