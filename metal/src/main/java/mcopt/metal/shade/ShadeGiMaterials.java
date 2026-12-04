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
import net.minecraft.tags.FluidTags;
import net.minecraft.world.level.block.Blocks;
import net.minecraft.world.level.block.CrossCollisionBlock;
import net.minecraft.world.level.block.LeavesBlock;
import net.minecraft.world.level.block.StainedGlassBlock;
import net.minecraft.world.level.block.StainedGlassPaneBlock;
import net.minecraft.world.level.block.TintedGlassBlock;
import net.minecraft.world.level.block.state.BlockState;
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
	private record Face(float[] rgb, int tint, int detail, float[] emission) {}
	private record Material(Face[] faces, byte[] untinted, boolean cutoutReady, boolean emissive) {}

	static void clear() {
		modelSet = null;
		models.clear();
		farModels.clear();
		farEmission.clear();
		glassDensity.clear();
		colors.clear();
		ShadeGiTextures.clear();
		ShadeGiArchitecture.clear();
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
			float power = 2.4f * lightStrength;
			cells.putFloat(offset+128, power).putFloat(offset+132, .28f*power).putFloat(offset+136, .045f*power).putFloat(offset+140, 1);
			return;
		}
		if (solid) {
			float kind = cells.getFloat(offset+12);
			boolean detailed = kind != 2;
			boolean authored = kind == 1 && material.emissive && pbrStrength > 0;
			if (material.untinted != null) {
				cells.put(offset, material.untinted, 0, 12);
				cells.put(offset+FACE_OFFSET, material.untinted, FACE_OFFSET, 96);
				if (authored) cells.put(offset+EMISSION_OFFSET, material.untinted, EMISSION_OFFSET, 12);
			} else {
				packFaces(cells, offset, material.faces, state, level, pos, authored);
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
		int emission = state.getLightEmission();
		if (emission == 0) return;

		float[] palette = mcopt.metal.shade.light.ColorLights.emitterColor(state.getBlock());
		float r, g, b;
		if (palette != null) {
			r = palette[0]; g = palette[1]; b = palette[2];
		} else if (solid) {
			float peak = Math.max(cells.getFloat(offset), Math.max(cells.getFloat(offset+4), cells.getFloat(offset+8)));
			r = peak > .01f ? cells.getFloat(offset)/peak : 1;
			g = peak > .01f ? cells.getFloat(offset+4)/peak : .8f;
			b = peak > .01f ? cells.getFloat(offset+8)/peak : .55f;
		} else {
			r = 1; g = .5f; b = .2f;
		}
		float levelFraction = emission / 15f;
		float power = 2.4f * levelFraction * levelFraction * lightStrength;
		cells.putFloat(offset+EMISSION_OFFSET, r*power).putFloat(offset+132, g*power).putFloat(offset+136, b*power).putFloat(offset+140, 1);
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

	static void writeWater(ByteBuffer cells, int offset, BlockState state, ClientLevel level, BlockPos pos) {
		putWaterDensity(cells, offset, level, pos);
		cells.putFloat(offset + 24, 2).putFloat(offset + 28, state.getFluidState().getHeight(level, pos));
	}

	private static void putWaterDensity(ByteBuffer cells, int offset, ClientLevel level, BlockPos pos) {
		int tint = waterTint[3] > 0 ? 0 : level.getBlockTint(pos, BiomeColors.WATER_COLOR_RESOLVER);
		cells.putFloat(offset, waterDensity[0][(tint >> 16) & 255])
			.putFloat(offset + 4, waterDensity[1][(tint >> 8) & 255]).putFloat(offset + 8, waterDensity[2][tint & 255]);
	}

	// The glass is transparent to hardware intersection queries. Store its optical density
	// separately so shadow rays and diffuse continuation can integrate the distance inside it.
	static void writeGlass(ByteBuffer cells, int offset, BlockState state, ClientLevel level, BlockPos pos) {
		boolean pane = state.getBlock() instanceof StainedGlassPaneBlock || state.is(Blocks.GLASS_PANE);
		boolean wet = pane && state.getValue(CrossCollisionBlock.WATERLOGGED);
		float[] density;
		if (state.is(Blocks.GLASS_PANE)) density = CLEAR_DENSITY;
		else if (state.getBlock() instanceof TintedGlassBlock) density = TINTED_DENSITY;
		else if (state.getBlock() instanceof StainedGlassBlock || pane)
			density = glassDensity.computeIfAbsent(state, ShadeGiMaterials::glassDensity);
		else return;
		if (!wet && density[0] + density[1] + density[2] == 0) return;
		cells.putFloat(offset, density[0]).putFloat(offset + 4, density[1]).putFloat(offset + 8, density[2]);
		cells.putFloat(offset + 24, pane ? 3 : 1);
		if (pane) {
			int arms = (state.getValue(CrossCollisionBlock.WEST) ? 1 : 0) | (state.getValue(CrossCollisionBlock.EAST) ? 2 : 0)
				| (state.getValue(CrossCollisionBlock.NORTH) ? 4 : 0) | (state.getValue(CrossCollisionBlock.SOUTH) ? 8 : 0);
			cells.putFloat(offset + 28, arms);
			if (wet) {
				// Transparent cells have no opaque face material. Its first slot holds the
				// surrounding liquid, whose occupied volume excludes the glass itself.
				putWaterDensity(cells, offset + FACE_OFFSET, level, pos);
				cells.putFloat(offset + FACE_OFFSET + 12, state.getFluidState().getHeight(level, pos));
			}
		}
	}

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
		return new Material(faces, untinted, detailed, emissive);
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
