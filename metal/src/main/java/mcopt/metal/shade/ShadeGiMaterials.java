// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.shade;

import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.IdentityHashMap;
import java.util.List;
import java.util.Map;
import mcopt.metal.mixin.ptgi.GiSpriteAccess;
import net.minecraft.client.Minecraft;
import net.minecraft.client.multiplayer.ClientLevel;
import net.minecraft.client.renderer.BiomeColors;
import net.minecraft.client.renderer.block.dispatch.BlockStateModelPart;
import net.minecraft.client.renderer.texture.TextureAtlasSprite;
import net.minecraft.client.resources.model.geometry.BakedQuad;
import net.minecraft.core.BlockPos;
import net.minecraft.core.Direction;
import net.minecraft.core.registries.Registries;
import net.minecraft.resources.Identifier;
import net.minecraft.tags.TagKey;
import net.minecraft.tags.FluidTags;
import net.minecraft.world.level.block.Block;
import net.minecraft.world.level.block.Blocks;
import net.minecraft.world.level.block.CrossCollisionBlock;
import net.minecraft.world.level.block.LeavesBlock;
import net.minecraft.world.level.block.LiquidBlock;
import net.minecraft.world.level.block.StainedGlassBlock;
import net.minecraft.world.level.block.StainedGlassPaneBlock;
import net.minecraft.world.level.block.TintedGlassBlock;
import net.minecraft.world.level.block.sounds.BlockSoundSets;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.level.block.state.properties.BooleanProperty;
import net.minecraft.client.renderer.chunk.ChunkSectionLayer;
import net.minecraft.world.level.EmptyBlockGetter;
import net.minecraft.util.RandomSource;

/** Secondary-hit materials. The six face records and radiance match GiCell in mcgi.h. */
final class ShadeGiMaterials {
	static final int STRIDE = 144;
	private static final int FACE_OFFSET = 32, EMISSION_OFFSET = 128;
	private static final Direction[] FACES = {Direction.WEST, Direction.EAST, Direction.DOWN, Direction.UP, Direction.NORTH, Direction.SOUTH};
	private static final float[] GREY = {.22f, .22f, .22f};
	private static final Face UNKNOWN = new Face(GREY, -1, 1, null);
	private static final float[] CLEAR_DENSITY = {0, 0, 0};
	private static final float[] TINTED_DENSITY = {16, 16, 16};
	private static final Map<BlockState, float[]> glassDensity = new IdentityHashMap<>();
	// Another mod's glass (moddedGlass): the Fabric convention's tags, and its kind per state.
	static final TagKey<Block> GLASS_BLOCKS = TagKey.create(Registries.BLOCK, Identifier.fromNamespaceAndPath("c", "glass_blocks")),
		GLASS_PANES = TagKey.create(Registries.BLOCK, Identifier.fromNamespaceAndPath("c", "glass_panes"));
	private static final Map<BlockState, Integer> moddedGlass = new IdentityHashMap<>();
	// Another mod's non-cube light source without a ColorLights colour: the colour of its brightest texture (emitterTexture).
	private static final Map<BlockState, float[]> emitterTextures = new IdentityHashMap<>();
	// Base-2 optical depth per block. Water vertices use a 2.2 transfer curve for biome tint
	// and a linear color for the user override, matching shadeWaterSigmaA / shadeWaterSigmaALin.
	private static final float[][] waterDensity = new float[3][256];
	private static final float[] waterTint = new float[4], previousWaterTint = new float[4];
	private static float waterClarity = Float.NaN;
	private static final float[] PURE_WATER = {.26f, .07f, .035f};
	private static final Map<BlockState, Material> models = new IdentityHashMap<>();
	private static final Map<BlockState, Material> farModels = new IdentityHashMap<>();
	private static final Map<TextureAtlasSprite, float[]> farEmission = new IdentityHashMap<>();
	private static final Map<TextureAtlasSprite, float[]> colors = new IdentityHashMap<>();
	private static Object modelSet;
	private static int pbrRevision;
	private static final float[] LINEAR = new float[256];
	static {
		for (int i = 0; i < LINEAR.length; i++) {
			float s = i / 255f;
			LINEAR[i] = s <= .04045f ? s / 12.92f : (float) Math.pow((s + .055f) / 1.055f, 2.4);
		}
	}
	static float linear(int component) { return LINEAR[component]; }
	// The frame's torch colour (ShadeFrame.torchLight): placed lights take their power from it (GiLampLight.plain), and with
	// mcopt.shade.ptgi.test.look.lamps (GiLampLight) their colour too (lampTorch, null while off). Set on the render thread
	// before sections are scanned; a change invalidates them (lampRevision for the distant scene).
	private static volatile float[] plainTorch = {3.8f, 1.62f, .38f};
	private static volatile float[] lampTorch;
	private static volatile boolean lampLavaTorch;
	// lava's light, normalised to its brightest channel
	private static final float[] LAVA_COLOUR = {1, .28f, .045f};
	// mcopt.shade.ptgi.test.look.falloff.level (0.5 to 3, default 1: physically scaled to the mod's lamp power), the player's
	// "Traced lamp brightness" slider: one scale on every placed light's power. Inverse-square transport is unchanged.
	static final String FALLOFF = "mcopt.shade.ptgi.test.look.falloff";
	private static volatile float lampLevel = 1;
	// mcopt.shade.ptgi.test.look.lampPower (GiLampLight.levels): each level's power from the total-energy match, null while off
	private static volatile float[] lampLevels;
	private static mcopt.metal.shade.light.GiLampLight lampTable;
	static volatile int lampRevision;
	private static mcopt.metal.shade.light.GiLampLight lamps() {
		if (lampTable == null) lampTable = mcopt.metal.shade.light.GiLampLight.parse(ShadeMsl.resource("colorlight.metal"));
		return lampTable;
	}
	/** Returns whether the placed lights' colours or level changed (sections must be written again). */
	static boolean updateLamps(ShadeFrame frame) {
		float[] plain = frame.torchLight().clone();
		float[] torch = Live.b(mcopt.metal.shade.light.GiLampLight.KEY, false) ? plain : null;
		boolean lavaTorch = "torch".equals(Live.s(mcopt.metal.shade.light.GiLampLight.KEY + ".lava", "own"));
		float level = Live.f(FALLOFF + ".level", 1f, .5f, 3f);
		String powerKey = mcopt.metal.shade.light.GiLampLight.POWER_KEY;
		float[] levels = mcopt.metal.shade.light.GiLampLight.levels(Live.b(powerKey, false) ? 1f : Live.f(powerKey, 0f, 0f, 4f),
			!"his".equals(Live.s(powerKey + ".levels", "square")));
		if (Arrays.equals(plain, plainTorch) && Arrays.equals(torch, lampTorch) && lavaTorch == lampLavaTorch && level == lampLevel
			&& Arrays.equals(levels, lampLevels)) return false;
		lampLavaTorch = lavaTorch;
		lampLevel = level;
		lampLevels = levels;
		if (torch != null) lamps();
		plainTorch = plain;
		lampTorch = torch;
		lampRevision++;
		return true;
	}
	private record Face(float[] rgb, int tint, int detail, float[] emission) {}
	// builtin: the emission masks are ShadeGiEmission's (mcopt.shade.ptgi.test.materials), not a pack's.
	// glowMask: the mean built-in mask over the faces that have one (ShadeGiMaterials.write's scale).
	private record Material(Face[] faces, byte[] untinted, boolean cutoutReady, boolean emissive, boolean builtin, float glowMask) {}

	static int blendGeneration; // a new glassBlend table is due (ShadePixelGi sends it again)

	static void clear() {
		blendGeneration++;
		modelSet = null;
		models.clear();
		farModels.clear();
		farEmission.clear();
		glassDensity.clear();
		moddedGlass.clear();
		emitterTextures.clear();
		colors.clear();
		ShadeGiTextures.clear();
		ShadeGiArchitecture.clear();
		ShadeGiSurfaces.clear();
	}

	static boolean reloadChanged() {
		Object current = Minecraft.getInstance().getModelManager().getBlockStateModelSet();
		if (modelSet == null) {
			modelSet = current;
			pbrRevision = ShadeGiPbr.materialRevision();
		}
		return current != modelSet || pbrRevision != ShadeGiPbr.materialRevision();
	}

	/** Scratch is zeroed at the start of a section, so air and non-emitting cells need no material writes. */
	static void write(ByteBuffer cells, int offset, BlockState state, ClientLevel level, BlockPos pos, boolean solid, float lightStrength, float pbrStrength) {
		Material material = solid && state.getBlock() != Blocks.LAVA ? models.computeIfAbsent(state, ShadeGiMaterials::model) : null;
		write(cells, offset, state, level, pos, solid, lightStrength, pbrStrength, material);
	}

	// A far-only block must not allocate texels or material indices in the local scene.
	static boolean writeFar(ByteBuffer cells, BlockState state, ClientLevel level, BlockPos pos, float lightStrength, float pbrStrength) {
		Material material = models.get(state);
		if (material == null) material = farModels.computeIfAbsent(state, key -> model(key, false));
		write(cells, 0, state, level, pos, true, lightStrength, pbrStrength, material);
		return material.untinted != null;
	}

	private static void write(ByteBuffer cells, int offset, BlockState state, ClientLevel level, BlockPos pos, boolean solid,
                              float lightStrength, float pbrStrength, Material material) {
		if (state.getBlock() == Blocks.LAVA) {
			// A fluid surface emits over its exposed area. Source and flowing states use
			// ninths of a block; a continuous column is full below its topmost cell.
			float height = state.getFluidState().getHeight(level, pos);
			cells.putFloat(offset+12, 4).putFloat(offset+28, Math.round(height*9)/9f);
			float[] torch = lampTorch;
			if (torch != null) {
				// mcopt.shade.ptgi.test.look.lamps: the coloured-light table has no lava class, so lava keeps its own colour and takes
				// only the rule's brightness, a torch's of level 15 (1.26 times its luminance without the switch, default torch); .lava=torch
				// gives it the torch colour the raster's class 0 has, for comparison
				float[] c = lamps().power(0, 15, torch, lightStrength, lampLevels, new float[3]);
				if (!lampLavaTorch) {
					float y = .2126f*c[0] + .7152f*c[1] + .0722f*c[2], own = .2126f + .7152f*.28f + .0722f*.045f;
					c[0] = y/own; c[1] = .28f*y/own; c[2] = .045f*y/own;
				}
				cells.putFloat(offset+128, c[0]).putFloat(offset+132, c[1]).putFloat(offset+136, c[2]).putFloat(offset+140, 1);
				return;
			}
			float[] c = mcopt.metal.shade.light.GiLampLight.plain(LAVA_COLOUR, 15, plainTorch, lightStrength, lampLevels, new float[3]);
			cells.putFloat(offset+128, c[0]).putFloat(offset+132, c[1]).putFloat(offset+136, c[2]).putFloat(offset+140, 1);
			return;
		}
		if (solid) {
			float kind = cells.getFloat(offset+12);
			boolean detailed = kind != 2;
			// A built-in mask (ShadeGiEmission) applies to the block's light-emitting states only: an unlit redstone ore
			// shares its texture with the lit one.
			boolean builtin = material.builtin && state.getLightEmission() > 0;
			boolean authored = kind == 1 && material.emissive && (builtin || (!material.builtin && pbrStrength > 0));
			if (material.untinted != null) {
				cells.put(offset, material.untinted, 0, 12);
				cells.put(offset+FACE_OFFSET, material.untinted, FACE_OFFSET, 96);
				if (authored) cells.put(offset+EMISSION_OFFSET, material.untinted, EMISSION_OFFSET, 12);
			} else {
				packFaces(cells, offset, material.faces, state, level, pos, authored);
			}
			if (authored && builtin) {
				// The mask decides which texels of each glowing face carry its light; how much and in what colour stay the
				// uniform emitter's U (the light level's power in ColorLights' colour, or the block's own as before). The
				// GPU (giAuthoredPower, code 3) emits mask x sky.w x U, with sky.w one over the glowing faces' mean mask, so
				// every glowing face emits on average what that face of the uniform block emitted: a block whose six faces
				// glow casts the same light as before, a furnace lights what is in front of it as before and its back and
				// sides stay dark. The emission slots keep U, the light-selection weight. The visible face shows U's glow on
				// the glowing texels only (ptgi_compose.metal).
				float[] uniform = uniformEmission(cells, offset, state, true, lightStrength);
				float scale = material.glowMask > 1e-6f ? 1 / material.glowMask : 0;
				cells.putFloat(offset+28, scale).putFloat(offset+140, 3);
				for (int k=0; k<3; k++) cells.putFloat(offset+EMISSION_OFFSET+k*4, scale > 0 ? uniform[k] : 0);
				return;
			}
			if (authored) {
				// GI_SURFACE_POWER × pi converts the emitter's sampled power to emitted radiance.
				// Four matches the visible labPBR emission multiplier in terrain_own.metal.
				float scale = 4f * pbrStrength * lightStrength / (1.5f * (float)Math.PI);
				cells.putFloat(offset+28, scale).putFloat(offset+140, 2);
				for (int k=0; k<3; k++) {
					int channel = offset+EMISSION_OFFSET+k*4;
					cells.putFloat(channel, cells.getFloat(channel)*scale);
				}
				return;
			}
			if (!detailed) {
				for (int i = 0; i < FACES.length; i++) cells.putFloat(offset+FACE_OFFSET+i*16+12, 1);
			}
		}
		float[] uniform = uniformEmission(cells, offset, state, solid, lightStrength);
		if (uniform == null) return;
		cells.putFloat(offset+EMISSION_OFFSET, uniform[0]).putFloat(offset+132, uniform[1]).putFloat(offset+136, uniform[2]).putFloat(offset+140, 1);
	}

	// A light source's uniform emission: its light level's power in the block's palette colour (or the colour of its
	// faces, written before this), or null for a block that emits no light.
	private static float[] uniformEmission(ByteBuffer cells, int offset, BlockState state, boolean solid, float lightStrength) {
		int emission = state.getLightEmission();
		if (emission == 0) return null;
		float[] torch = lampTorch;
		if (torch != null) {
			// mcopt.shade.ptgi.test.look.lamps: the untraced coloured lighting's colour and level for this light (GiLampLight)
			return lamps().power(mcopt.metal.shade.light.ColorLights.emitterClass(state.getBlock()), emission, torch, lightStrength * lampLevel, lampLevels, new float[3]);
		}

		float[] palette = mcopt.metal.shade.light.ColorLights.emitterColor(state.getBlock());
		if (palette == null) palette = GiDimensions.emitterColor(state.getBlock()); // null unless the dimensions switch is on
		float[] colour = palette;
		if (colour == null && solid) {
			float peak = Math.max(cells.getFloat(offset), Math.max(cells.getFloat(offset+4), cells.getFloat(offset+8)));
			colour = peak > .01f ? new float[] {cells.getFloat(offset)/peak, cells.getFloat(offset+4)/peak, cells.getFloat(offset+8)/peak}
				: new float[] {1, .8f, .55f};
		}
		if (colour == null && !solid) colour = emitterTexture(state);
		// null: the torch's own colour; lampLevel: mcopt.shade.ptgi.test.look.falloff.level
		return mcopt.metal.shade.light.GiLampLight.plain(colour, emission, plainTorch, lightStrength * lampLevel, lampLevels, new float[3]);
	}

	static boolean updateWater() {
		float clarity = ShadeSettings.clarity();
		ShadeSettings.waterTint(waterTint);
		if (clarity == waterClarity && Arrays.equals(previousWaterTint, waterTint)) return false;
		System.arraycopy(waterTint, 0, previousWaterTint, 0, 4);
		waterClarity = clarity;
		for (int c = 0; c < 3; c++) {
			for (int v = 0; v < 256; v++) {
				double tint = waterTint[3] > 0 ? waterTint[c] : Math.pow(v / 255.0, 2.2);
				double sigma = (PURE_WATER[c] - .09 * Math.log(Math.max(tint, .004))) / clarity + .022;
				waterDensity[c][v] = (float)(sigma / Math.log(2));
			}
		}
		return true;
	}

	static void writeWaterloggedModel(ByteBuffer cells, int offset, BlockState state, ClientLevel level, BlockPos pos) {
		var fluid = state.getFluidState();
		if (!fluid.is(FluidTags.WATER) || state.getLightEmission() != 0) return;
		// Keep the model's albedo and face data. Negative radiance components are reserved
		// for the liquid around a nonemitting partial block.
		int medium = offset + EMISSION_OFFSET;
		putWaterDensity(cells, medium, level, pos);
		for (int channel = medium; channel < medium + 12; channel += 4)
			cells.putFloat(channel, -cells.getFloat(channel));
		cells.putFloat(medium + 12, -fluid.getHeight(level, pos));
	}
	static void writePlant(ByteBuffer cells, int offset, BlockState state, ClientLevel level, BlockPos pos,
						   int tintIndex) {
		var delta = state.getOffset(pos);
		cells.putFloat(offset + 32, (float)delta.x)
			.putFloat(offset + 36, (float)delta.y)
			.putFloat(offset + 40, (float)delta.z)
			.putFloat(offset + 44, -1);
		int tint = 0xffffff;
		if (tintIndex >= 0) {
			var source = Minecraft.getInstance().getBlockColors().getTintSource(state, tintIndex);
			if (source != null)
				tint = source.colorInWorld(state, level, pos);
		}
		for (int c = 0; c < 3; c++)
			cells.putFloat(offset + 48 + 4 * c, LINEAR[(tint >> (16 - 8 * c)) & 255]);
		cells.putFloat(offset + 60, ShadeFoliage.tracedPlantClass(state));
	}

	/** Water, and another mod's liquid block whose fluid has the water tag (vanilla: Blocks.WATER alone). */
	static boolean water(BlockState state) {
		return state.is(Blocks.WATER) || (state.getBlock() instanceof LiquidBlock && state.getFluidState().is(FluidTags.WATER));
	}

	static void writeWater(ByteBuffer cells, int offset, BlockState state, ClientLevel level, BlockPos pos) {
		putWaterDensity(cells, offset, level, pos);
		cells.putFloat(offset + 24, 2).putFloat(offset + 28, state.getFluidState().getHeight(level, pos));
	}

	private static void putWaterDensity(ByteBuffer cells, int offset, ClientLevel level, BlockPos pos) {
		int tint = waterTint[3] > 0 ? 0 : level.getBlockTint(pos, BiomeColors.WATER_COLOR_RESOLVER);
		cells.putFloat(offset, waterDensity[0][(tint >> 16) & 255])
			.putFloat(offset + 4, waterDensity[1][(tint >> 8) & 255]).putFloat(offset + 8, waterDensity[2][tint & 255]);
	}

	private static boolean paneTint; // mcopt.shade.ptgi.test.look.glassTint (GiGlassTint)

	/** Reads look.glassTint; true when it changed, so the cells must be written again. */
	static boolean updateGlass() {
		boolean on = Live.b(GiGlassTint.KEY, false);
		if (on == paneTint) return false;
		paneTint = on;
		return true;
	}

	// The glass is transparent to hardware intersection queries. Store its optical density
	// separately so shadow rays and diffuse continuation can integrate the distance inside it.
	static void writeGlass(ByteBuffer cells, int offset, BlockState state, ClientLevel level, BlockPos pos) {
		boolean pane = state.getBlock() instanceof StainedGlassPaneBlock || state.is(Blocks.GLASS_PANE);
		float[] density;
		if (state.is(Blocks.GLASS_PANE)) density = CLEAR_DENSITY;
		else if (state.getBlock() instanceof TintedGlassBlock) density = TINTED_DENSITY;
		else if (state.getBlock() instanceof StainedGlassBlock || pane)
			density = glassDensity.computeIfAbsent(state, ShadeGiMaterials::glassDensity);
		else {
			// Another mod's glass absorbs what its texture's colour leaves, as stained glass does.
			int kind = moddedGlass(state);
			if (kind == 0) return;
			pane = (kind & 3) == 2;
			density = glassDensity.computeIfAbsent(state, s -> {
				try {
					return glassDensity(s);
				} catch (RuntimeException unavailable) {
					return CLEAR_DENSITY;
				}
			});
		}
		boolean wet = pane && flag(state, CrossCollisionBlock.WATERLOGGED);
		if (!wet && density[0] + density[1] + density[2] == 0) return;
		float k = GiGlassTint.scale(pane, paneTint); // look.glassTint: a pane tints as a block (1 otherwise)
		cells.putFloat(offset, density[0] * k).putFloat(offset + 4, density[1] * k).putFloat(offset + 8, density[2] * k);
		cells.putFloat(offset + 24, pane ? 3 : 1);
		if (pane) {
			int arms = arms(state);
			cells.putFloat(offset + 28, arms);
			if (wet) {
				// Transparent cells have no opaque face material. Its first slot holds the
				// surrounding liquid, whose occupied volume excludes the glass itself.
				putWaterDensity(cells, offset + FACE_OFFSET, level, pos);
				cells.putFloat(offset + FACE_OFFSET + 12, state.getFluidState().getHeight(level, pos));
			}
		}
	}

	/**
	 * The traced glass mirror's glass kinds (GiGlassIds in ptgi_glass_reflections.metal): a byte per block state id, up to the
	 * highest glass state, with bits 0-1 block 1 or pane 2, bit 2 stained or tinted, bits 4-7 a pane state's arms (west 1,
	 * east 2, north 4, south 8, as writeGlass packs them). It names every glass of the game, because the cells do not mark
	 * all of it: clear glass and dry clear panes have no density, and neither have the stained glasses whose texture leaves
	 * no colour to absorb (white, light grey, grey), so writeGlass leaves their cells empty. Block state ids stay the same
	 * for the game.
	 */
	static byte[] glassIds() {
		var kinds = new java.util.HashMap<Integer, Integer>();
		int highest = -1;
		for (Block block : net.minecraft.core.registries.BuiltInRegistries.BLOCK) {
			boolean pane = block == Blocks.GLASS_PANE || block instanceof StainedGlassPaneBlock;
			boolean stained = block instanceof StainedGlassBlock || block instanceof TintedGlassBlock || block instanceof StainedGlassPaneBlock;
			boolean vanilla = pane || stained || block == Blocks.GLASS;
			if (!vanilla && Identifier.DEFAULT_NAMESPACE.equals(net.minecraft.core.registries.BuiltInRegistries.BLOCK.getKey(block).getNamespace())) continue;
			for (BlockState state : block.getStateDefinition().getPossibleStates()) {
				// Another mod's glass (moddedGlass): its translucent kind is drawn and reflected by the translucent pass, as stained glass is.
				int kind = vanilla ? (pane ? 2 : 1) | (stained ? 4 : 0) : moddedGlass(state);
				if (kind == 0) continue;
				if ((kind & 3) == 2) kind |= arms(state) << 4;
				int id = Block.getId(state);
				kinds.put(id, kind);
				highest = Math.max(highest, id);
			}
		}
		byte[] out = new byte[highest + 1];
		kinds.forEach((id, kind) -> out[id] = (byte) (int) kind);
		return out;
	}

	/**
	 * What a traced mirror ray keeps through each stained or tinted glass as the author draws it (GiGlassBlend in
	 * ptgi_water_reflections.metal): a word per block state id up to the highest glass state, the texture's mean of
	 * (1 - alpha) + alpha x colour (linear) x 255 in bits 0-23 and bit 24 set; 0 for anything else. His translucent pass blends
	 * the glass's face over the scene behind it by the texel's alpha, so that is the share of the scene a mirror ray sees
	 * through one entered pane or run of blocks (writeGlass's density, a saturated reading of the same texture, stays the light
	 * through glass onto surfaces). Render thread, after the models load.
	 */
	static int[] glassBlend() {
		byte[] kinds = glassIds();
		int[] out = new int[kinds.length];
		for (Block block : net.minecraft.core.registries.BuiltInRegistries.BLOCK)
			for (BlockState state : block.getStateDefinition().getPossibleStates()) {
				int id = Block.getId(state);
				if (id >= kinds.length || (kinds[id] & 4) == 0) continue;
				try {
					var model = Minecraft.getInstance().getModelManager().getBlockStateModelSet().get(state);
					var sprite = model.particleMaterial().sprite().contents();
					var image = ((GiSpriteAccess) sprite).mcopt$giSourceImage();
					double[] kept = new double[3];
					int samples = 0, step = Math.max(1, Math.max(sprite.width(), sprite.height()) / 32);
					for (int y = 0; y < sprite.height(); y += step)
						for (int x = 0; x < sprite.width(); x += step) {
							int pixel = image.getPixel(x, y);
							float alpha = (pixel >>> 24) / 255f;
							for (int c = 0; c < 3; c++) kept[c] += 1 - alpha + alpha * LINEAR[(pixel >> (16 - 8 * c)) & 255];
							samples++;
						}
					int word = 1 << 24;
					for (int c = 0; c < 3; c++) word |= Math.clamp(Math.round(kept[c] / Math.max(samples, 1) * 255), 0, 255) << (8 * c);
					out[id] = word;
				} catch (RuntimeException unavailable) {
					// (no sprite: the mirror absorbs through it as before)
				}
			}
		return out;
	}

	// A pane's arms, as writeGlass packs them: west 1, east 2, north 4, south 8.
	private static int arms(BlockState state) {
		return (flag(state, CrossCollisionBlock.WEST) ? 1 : 0) | (flag(state, CrossCollisionBlock.EAST) ? 2 : 0)
			| (flag(state, CrossCollisionBlock.NORTH) ? 4 : 0) | (flag(state, CrossCollisionBlock.SOUTH) ? 8 : 0);
	}
	private static boolean flag(BlockState state, BooleanProperty property) {
		return state.hasProperty(property) && state.getValue(property);
	}

	/** 1 a glass block, 2 a glass pane (vanilla's or another mod's, as glassIds names them), 0 anything else. */
	static int glassKind(BlockState state) {
		Block block = state.getBlock();
		if (block == Blocks.GLASS_PANE || block instanceof StainedGlassPaneBlock) return 2;
		if (block == Blocks.GLASS || block instanceof StainedGlassBlock || block instanceof TintedGlassBlock) return 1;
		return moddedGlass(state) & 3;
	}

	/**
	 * Another mod's glass: 1 a full block, 2 a pane (a cross-connecting block), plus 4 when its model draws translucent quads;
	 * 0 for anything else and for every vanilla block (the glass table above decides those, unchanged). Glass is a block
	 * the Fabric convention tags c:glass_blocks or c:glass_panes, or one that does not occlude, sounds like glass, emits no
	 * light and whose model draws no solid quad (modded glass without the tags; also another mod's ice, which absorbs
	 * as its texture says). Render thread (the baked model); once per state.
	 */
	static int moddedGlass(BlockState state) {
		Block block = state.getBlock();
		if (Identifier.DEFAULT_NAMESPACE.equals(net.minecraft.core.registries.BuiltInRegistries.BLOCK.getKey(block).getNamespace())) return 0;
		return moddedGlass.computeIfAbsent(state, s -> {
			try {
				return moddedGlassKind(s);
			} catch (RuntimeException needsWorld) {
				// A shape or sound that reads the world: not glass, tried once (an exception here would stop path tracing).
				return 0;
			}
		});
	}
	static boolean glassSound(BlockState s) {
		return BlockSoundSets.GLASS.equals(s.getSounds().orElse(null));
	}
	private static int moddedGlassKind(BlockState s) {
		Block block = s.getBlock();
		boolean pane = block instanceof CrossCollisionBlock && !(block instanceof net.minecraft.world.level.block.FenceBlock);
		boolean cube = Block.isShapeFullBlock(s.getShape(EmptyBlockGetter.INSTANCE, BlockPos.ZERO));
		if (!pane && !cube) return 0;
		boolean tagged = pane ? s.is(GLASS_PANES) : s.is(GLASS_BLOCKS);
		boolean solid = false, translucent = false, any = false;
		try {
			var model = Minecraft.getInstance().getModelManager().getBlockStateModelSet().get(s);
			List<BlockStateModelPart> parts = new ArrayList<>();
			model.collectParts(RandomSource.create(42), parts);
			for (var part : parts)
				for (int i = 0; i <= FACES.length; i++)
					for (var q : part.getQuads(i == FACES.length ? null : FACES[i])) {
						var layer = q.materialInfo().layer();
						any = true;
						solid |= layer == ChunkSectionLayer.SOLID;
						translucent |= layer == ChunkSectionLayer.TRANSLUCENT;
					}
		} catch (RuntimeException unavailable) {
			any = false;
		}
		boolean looks = !s.canOcclude() && glassSound(s) && s.getLightEmission() == 0 && any && !solid;
		return tagged || looks ? (pane ? 2 : 1) | (translucent ? 4 : 0) : 0;
	}

	/**
	 * The light colour of another mod's light source that is not a full cube and has no ColorLights colour: its brightest
	 * texture's mean, normalised to its peak, as a full-cube emitter's faces give it (a blue lamp casts blue light, not the
	 * torch's). Null keeps the torch's colour: every vanilla block (as before), flames (torches, fire, campfires, candles:
	 * their texture's mean is the stick's or the wax's, their light the torch's), and a texture too dark to say.
	 */
	private static float[] emitterTexture(BlockState state) {
		var key = net.minecraft.core.registries.BuiltInRegistries.BLOCK.getKey(state.getBlock());
		String path = key.getPath();
		if (Identifier.DEFAULT_NAMESPACE.equals(key.getNamespace()) || path.endsWith("torch") || path.endsWith("fire") ||
			path.endsWith("candle")) return null;
		float[] colour = emitterTextures.computeIfAbsent(state, s -> {
			float[] best = null;
			try {
				var model = Minecraft.getInstance().getModelManager().getBlockStateModelSet().get(s);
				List<BlockStateModelPart> parts = new ArrayList<>();
				model.collectParts(RandomSource.create(42), parts);
				List<TextureAtlasSprite> sprites = new ArrayList<>();
				sprites.add(model.particleMaterial().sprite());
				for (var part : parts)
					for (int i = 0; i <= FACES.length; i++)
						for (var q : part.getQuads(i == FACES.length ? null : FACES[i])) sprites.add(q.materialInfo().sprite());
				for (var sprite : sprites) {
					float[] mean = mean(sprite);
					if (best == null || Math.max(mean[0], Math.max(mean[1], mean[2])) > Math.max(best[0], Math.max(best[1], best[2]))) best = mean;
				}
			} catch (RuntimeException unavailable) {
				return NO_COLOUR;
			}
			float peak = best == null ? 0 : Math.max(best[0], Math.max(best[1], best[2]));
			return peak > .01f ? new float[] {best[0]/peak, best[1]/peak, best[2]/peak} : NO_COLOUR;
		});
		return colour.length == 3 ? colour : null;
	}
	private static final float[] NO_COLOUR = {};

	private static float smooth(float a, float b, float value) {
		float t = Math.clamp((value-a)/(b-a), 0f, 1f);
		return t*t*(3-2*t);
	}

	/** Mean unit-thickness transmission, following the existing shadow_tint_fs glass colour transform. */
	private static float[] glassDensity(BlockState state) {
		var model = Minecraft.getInstance().getModelManager().getBlockStateModelSet().get(state);
		var sprite = model.particleMaterial().sprite().contents();
		var image = ((GiSpriteAccess)sprite).mcopt$giSourceImage();
		float[] transmission = new float[3];
		int samples = 0, step = Math.max(1, Math.max(sprite.width(),sprite.height())/32);
		for (int y=0; y<sprite.height(); y+=step) for (int x=0; x<sprite.width(); x+=step) {
			int pixel = image.getPixel(x,y);
			float r=(pixel>>16 & 255)/255f, g=(pixel>>8 & 255)/255f, b=(pixel & 255)/255f;
			float peak=Math.max(1e-4f,Math.max(r*r*r,Math.max(g*g*g,b*b*b)));
			float luma=smooth(.02f,.25f, .2126f*r + .7152f*g + .0722f*b);
			float alpha=smooth(.03f,.3f,(pixel>>>24)/255f);
			transmission[0] += 1-alpha + alpha*r*r*r/peak*luma;
			transmission[1] += 1-alpha + alpha*g*g*g/peak*luma;
			transmission[2] += 1-alpha + alpha*b*b*b/peak*luma;
			samples++;
		}
		for (int i=0;i<3;i++) transmission[i]=(float)(-Math.log(Math.clamp(transmission[i]/samples,1f/65536f,1f))/Math.log(2));
		return transmission;
	}

	static boolean leaf(BlockState state) {
		return state.getBlock() instanceof LeavesBlock && models.computeIfAbsent(state, ShadeGiMaterials::model).cutoutReady;
	}

	private static void packFaces(ByteBuffer cells, int offset, Face[] faces, BlockState state, ClientLevel level, BlockPos pos, boolean emissive) {
		float red = 0, green = 0, blue = 0;
		int lastIndex = -1, tint = 0xffffff;
		for (int i = 0; i < faces.length; i++) {
			Face face = faces[i];
			if (face.tint != lastIndex) {
				lastIndex = face.tint;
				var source = lastIndex >= 0 ? Minecraft.getInstance().getBlockColors().getTintSource(state, lastIndex) : null;
				tint = source == null ? 0xffffff : source.colorInWorld(state, level, pos);
			}
			float r = face.rgb[0] * LINEAR[tint>>16 & 255], g = face.rgb[1] * LINEAR[tint>>8 & 255], b = face.rgb[2] * LINEAR[tint & 255];
			int faceOffset = offset + FACE_OFFSET + i*16;
			cells.putFloat(faceOffset, r).putFloat(faceOffset+4, g).putFloat(faceOffset+8, b).putFloat(faceOffset+12, face.detail);
			if (emissive && face.emission != null) {
				for (int k = 0; k < 3; k++) {
					int channel = offset+EMISSION_OFFSET+k*4;
					cells.putFloat(channel, cells.getFloat(channel) + face.emission[k]*LINEAR[tint>>(16-8*k) & 255]/6);
				}
			}
			red += r; green += g; blue += b;
		}
		cells.putFloat(offset, red/6).putFloat(offset+4, green/6).putFloat(offset+8, blue/6);
	}

	private static Material model(BlockState state) { return model(state, true); }

	private static Material model(BlockState state, boolean detailedFaces) {
		Face[] faces = new Face[6];
		Arrays.fill(faces, UNKNOWN);
		boolean builtin = false;
		float glowMask = 0;
		int glowFaces = 0;
		try {
			var model = Minecraft.getInstance().getModelManager().getBlockStateModelSet().get(state);
			List<BlockStateModelPart> parts = new ArrayList<>();
			model.collectParts(RandomSource.create(42), parts);
			for (int i = 0; i < FACES.length; i++) {
				int count = 0;
				BakedQuad faceQuad = null;
				for (var part : parts) {
					for (var q : part.getQuads(FACES[i])) {
						if (faceQuad == null) faceQuad = q;
						count++;
					}
					for (var q : part.getQuads(null)) {
						if (q.direction() != FACES[i]) continue;
						if (faceQuad == null) faceQuad = q;
						count++;
					}
				}
				var sprite = faceQuad == null ? model.particleMaterial().sprite() : faceQuad.materialInfo().sprite();
				float[] mean = colors.computeIfAbsent(sprite, ShadeGiMaterials::average);
				int detail = detailedFaces && count == 1 && (state.isSolidRender() || state.getBlock() instanceof LeavesBlock) ? ShadeGiTextures.register(faceQuad, mean) : 1;
				float[] emission = detailedFaces ? (detail >= 2 ? ShadeGiTextures.emission(sprite) : null)
                        : farEmission.computeIfAbsent(sprite, ShadeGiTextures::meanEmission);
				if (detailedFaces && detail >= 2 && ShadeGiTextures.builtinEmission(sprite)) {
                	builtin = true;
                	glowMask += ShadeGiTextures.maskMean(sprite);
                	glowFaces++;
				}
				faces[i] = new Face(mean, faceQuad == null ? -1 : faceQuad.materialInfo().tintIndex(), detail, emission);
			}
		} catch (RuntimeException ignored) {
			// A procedural model can lack a readable base sprite. Its known faces still participate.
		}
		boolean tinted = false, detailed = true, emissive = false;
		for (Face face : faces) { tinted |= face.tint >= 0; detailed &= face.detail >= 2; emissive |= face.emission != null; }
		byte[] untinted = null;
		if (!tinted) {
			untinted = new byte[STRIDE];
			packFaces(ByteBuffer.wrap(untinted).order(ByteOrder.LITTLE_ENDIAN), 0, faces, state, null, null, emissive);
		}
		return new Material(faces, untinted, detailed, emissive, builtin, glowFaces > 0 ? glowMask / glowFaces : 0);
	}

	static float[] mean(TextureAtlasSprite sprite) {
		return colors.computeIfAbsent(sprite, ShadeGiMaterials::average);
	}

	private static float[] average(TextureAtlasSprite sprite) {
		var contents = sprite.contents();
		var image = ((GiSpriteAccess) contents).mcopt$giSourceImage();
		int width = contents.width(), height = contents.height();
		int step = Math.max(1, Math.max(width, height) / 32);
		double r = 0, g = 0, b = 0, total = 0;
		for (int y = 0; y < height; y += step) for (int x = 0; x < width; x += step) {
			int pixel = image.getPixel(x, y), alpha = pixel >>> 24;
			if (alpha < 16) continue;
			r += LINEAR[pixel>>16 & 255]*alpha; g += LINEAR[pixel>>8 & 255]*alpha; b += LINEAR[pixel & 255]*alpha; total += alpha;
		}
		return total > 0 ? new float[] {(float)(r/total), (float)(g/total), (float)(b/total)} : GREY;
	}
	private ShadeGiMaterials() {}
}
