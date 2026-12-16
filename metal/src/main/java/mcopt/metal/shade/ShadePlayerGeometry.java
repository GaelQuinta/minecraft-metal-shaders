// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.shade;

import static java.lang.foreign.ValueLayout.JAVA_FLOAT;
import static java.lang.foreign.ValueLayout.JAVA_INT;
import static java.lang.foreign.ValueLayout.JAVA_LONG;

import com.mojang.blaze3d.vertex.PoseStack;
import com.mojang.blaze3d.vertex.QuadInstance;
import com.mojang.blaze3d.vertex.VertexConsumer;
import java.lang.foreign.FunctionDescriptor;
import java.lang.foreign.Linker;
import java.lang.invoke.MethodHandle;
import java.util.List;
import mcopt.metal.MetalBridge;
import mcopt.metal.mixin.ptgi.GiRenderSetupAccess;
import mcopt.metal.mixin.ptgi.GiRenderTypeAccess;
import mcopt.metal.mixin.ptgi.GiTextureBindingAccess;
import mcopt.metal.shade.shadow.EntityCasters;
import net.minecraft.client.Minecraft;
import net.minecraft.client.gui.Font;
import net.minecraft.client.model.Model;
import net.minecraft.client.player.LocalPlayer;
import net.minecraft.client.renderer.OrderedSubmitNodeCollector;
import net.minecraft.client.renderer.SubmitNodeCollector;
import net.minecraft.client.renderer.block.MovingBlockRenderState;
import net.minecraft.client.renderer.block.dispatch.BlockStateModelPart;
import net.minecraft.client.renderer.entity.EntityRenderDispatcher;
import net.minecraft.client.renderer.entity.state.EntityRenderState;
import net.minecraft.client.renderer.feature.ModelFeatureRenderer;
import net.minecraft.client.renderer.gizmos.DrawableGizmoPrimitives;
import net.minecraft.client.renderer.item.ItemStackRenderState;
import net.minecraft.client.renderer.rendertype.RenderType;
import net.minecraft.client.renderer.state.level.CameraRenderState;
import net.minecraft.client.renderer.state.level.LevelRenderState;
import net.minecraft.client.renderer.state.level.QuadParticleRenderState;
import net.minecraft.client.renderer.texture.UvMapping;
import net.minecraft.client.resources.model.geometry.BakedQuad;
import net.minecraft.client.resources.model.geometry.ItemQuads;
import net.minecraft.network.chat.Component;
import net.minecraft.resources.Identifier;
import net.minecraft.util.FormattedCharSequence;
import net.minecraft.world.item.ItemDisplayContext;
import net.minecraft.world.phys.Vec3;
import net.minecraft.world.phys.shapes.VoxelShape;
import org.joml.Quaternionf;
import org.lwjgl.system.MemoryUtil;

/**
 * The local player's posed model for traced reflections (the preview switch mcopt.shade.ptgi.test.reflections). The game
 * never draws the camera entity in first person, so the draw tap that feeds ShadeEntityGeometry never sees it. Instead,
 * once a frame (LevelRenderer.submitEntities, PathGiPlayerGeometryMixin), the player is extracted and submitted as the
 * game would in third person, but into a collector of our own that runs the models and items on the CPU into one vertex
 * list: nothing reaches the screen. The quads go to a primitive acceleration structure of their own (GiPlayer in
 * mcgientities.m) that only reflection rays intersect, so GI is unchanged. Also in third person, so a reflection shows the
 * player whether or not "Trace entity models" is on. Off, it costs one property read a frame. The same model casts the
 * player's sun shadow in first person (SUN, on by default), which the author's shadow map cannot have.
 */
public final class ShadePlayerGeometry {
	static final String KEY = GiTestKey.REFLECTIONS;
	// Test looks and readouts, read every frame like the switch itself (config/mcopt.properties or JVM properties):
	// DEBUG draws every mirrored hit on the model flat magenta at full strength, a placement check; LOG prints once a
	// second what was captured (view, quads, draws, the model's height range around the eye); LIGHTS (on by default) lights
	// the reflected model with block light as well as sun and sky; STRENGTH (ShadePixelGi) is the look option that sets a
	// least reflectance for the traced mirror's water near the normal, in percent (0, physical, by default).
	static final String DEBUG = KEY + ".playerDebug", LOG = KEY + ".playerLog", LIGHTS = KEY + ".playerLights",
		STRENGTH = KEY + ".strength";
	// The player's model in GI's entity trace as well (blocks and bounces traced light), off by default. In first person the
	// head, which holds the camera, is left out; the player's own held light is never shadowed by it (giMovingCore).
	static final String IN_LIGHT = "mcopt.shade.ptgi.test.playerInLight";
	// On by default under the switch: false leaves the player's model out of the mirrors (a quality level's knob, GiBudget).
	static final String PLAYER = KEY + ".player";
	// The player's sun shadow in first person, traced against this model (gi_player_sun, look bit 6), at every level. On by
	// default; in third person the author's entity casters draw it, and a spectator or an invisible player casts none.
	static final String SUN = "mcopt.shade.ptgi.test.playerSun";
	private static final boolean STATS = ShadeExperimental.PTGI_DEV && Boolean.getBoolean("mcopt.shade.ptgi.playerGeometry.stats"); // (developer aid)
	// GI_PLAYER_STRIDE, GI_PLAYER_QUADS and GI_PLAYER_DRAWS in mcgientities.h; a draw record is GiPlayerDrawInput.
	private static final int STRIDE = 24, MAX_QUADS = 8192, MAX_DRAWS = 64, DRAW_BYTES = 24;
	private static long vertices, draws;
	private static int capacity, vertexCount, drawCount, drawStart, dropped;
	private static long drawTexture; // 0: the flat grey stand-in (mcgientities.m) for a model whose texture was not found
	private static float drawCutoff;
	private static boolean drawActive, drawTapped, logging;
	// Why submissions were refused this frame (LOG), and what each submission was, at most NOTES of them.
	private static int outlines, unlisted, quadBudget, drawBudget, grey;
	private static final int NOTES = 16;
	private static final StringBuilder notes = new StringBuilder();
	private static int noted;
	private static final java.util.Map<String, Integer> refusedBy = new java.util.TreeMap<>();
	private static boolean sent;
	private static long nextLog;

	private static final class Native {
		private static MethodHandle function(String name, FunctionDescriptor desc) {
			return Linker.nativeLinker().downcallHandle(MetalBridge.library().find(name).orElseThrow(), desc);
		}
		static final MethodHandle SET = function("mc_gipixel_player_set",
			FunctionDescriptor.of(JAVA_INT, JAVA_LONG, JAVA_LONG, JAVA_INT, JAVA_LONG, JAVA_INT, JAVA_INT));
		static final MethodHandle STATS = function("mc_gipixel_player_stats", FunctionDescriptor.of(JAVA_LONG, JAVA_LONG));
		static final MethodHandle COST = function("mc_gipixel_player_cost", FunctionDescriptor.of(JAVA_LONG, JAVA_LONG));
		static final MethodHandle LOOK = function("mc_gipixel_player_look", FunctionDescriptor.ofVoid(JAVA_LONG, JAVA_INT));
		static final MethodHandle LIGHT_QUADS = function("mc_gipixel_player_light_quads", FunctionDescriptor.of(JAVA_INT, JAVA_LONG));
		static final MethodHandle SUN = function("mc_gipixel_player_sun", FunctionDescriptor.ofVoid(JAVA_LONG, JAVA_FLOAT, JAVA_FLOAT, JAVA_FLOAT));
	}

	private ShadePlayerGeometry() {}

	/** End of LevelRenderer.submitEntities. */
	public static void capture(EntityRenderDispatcher dispatcher, LevelRenderState level) {
		long pixels = ShadePathGi.ready() ? ShadePixelGi.nativeState() : 0;
		if (pixels == 0) { sent = false; return; }
		// (PLAYER false keeps the model out of the mirrors: captured only for the player-in-light switch or the sun shadow, sent
		// with look bit 5)
		boolean inLight = Live.b(IN_LIGHT, false), mirrors = Live.b(KEY, false) && Live.b(PLAYER, true), on = mirrors || inLight || sunShadow(level);
		if (!on && !sent) return;
		long cpu = ShadeGiTimings.cpuMark();
		try {
			capture(dispatcher, level, on, inLight, mirrors, pixels);
		} finally {
			ShadeGiTimings.cpuAdd(cpu);
		}
	}

	/**
	 * The player's sun shadow is traced this frame: the switch is on, the camera is the player's own in first person, the player
	 * is neither a spectator nor invisible, and the author's shadows and entity shadows are on (without them no entity casts a
	 * sun shadow in third person either; EntityCasters, its live pause included).
	 */
	private static boolean sunShadow(LevelRenderState level) {
		Minecraft mc = Minecraft.getInstance();
		LocalPlayer player = mc.player;
		return Live.b(SUN, true) && level.cameraRenderState.isFirstPerson && player != null && mc.getCameraEntity() == player
			&& !player.isSpectator() && !player.isInvisible() && Shade.frame().shadowsEnabled && EntityCasters.ON
			&& !Boolean.getBoolean("mcopt.shade.entityShadows.pause");
	}

	private static void capture(EntityRenderDispatcher dispatcher, LevelRenderState level, boolean on, boolean inLight, boolean mirrors,
	                            long pixels) {
		try {
			Minecraft mc = Minecraft.getInstance();
			LocalPlayer player = mc.player;
			int quads = 0;
			boolean log = STATS || ShadeExperimental.PTGI_DEV && Live.b(LOG, false), firstPerson = level.cameraRenderState.isFirstPerson;
			boolean sun = sunShadow(level);
			if (sun) {
				// The author's soft shadow's spread (shade_m2.metal shadeShadow2): his sun radius for the penumbra, his least
				// blur and his near cascade's blocks per texel.
				java.nio.ByteBuffer look = ShadeBindings.currentLook().order(java.nio.ByteOrder.LITTLE_ENDIAN);
				Native.SUN.invokeExact(pixels, (float)Math.tan(look.getFloat(ShadeLook.USER0) * 1.6f), look.getFloat(ShadeLook.LOOK2B + 12),
					Shade.frame().cascadeTexel0);
			}
			String view = player == null ? "no player" : mc.getCameraEntity() != player ? "camera on another entity"
				: firstPerson ? "first person" : "third person";
			Native.LOOK.invokeExact(pixels, (ShadeExperimental.PTGI_DEV && Live.b(DEBUG, false) ? 1 : 0) | (Live.b(LIGHTS, true) ? 2 : 0) | (inLight ? 4 : 0)
				| (firstPerson ? 8 : 0) | (Live.b(ShadeEntityGeometry.KEY, false) && !firstPerson ? 16 : 0) | (mirrors ? 0 : 32) | (sun ? 64 : 0)
				| Math.round(Live.f(STRENGTH, 0, 0, 100)) << 8);
			if (on && player != null && mc.level != null && mc.getCameraEntity() == player) {
				float partial = mc.getDeltaTracker().getGameTimeDeltaPartialTick(!mc.level.tickRateManager().isEntityFrozen(player));
				EntityRenderState state = dispatcher.extractEntity(player, partial);
				CameraRenderState camera = level.cameraRenderState;
				vertexCount = drawCount = drawStart = dropped = outlines = unlisted = quadBudget = drawBudget = grey = noted = 0;
				drawTexture = 0;
				drawActive = false;
				logging = log;
				notes.setLength(0);
				refusedBy.clear();
				dispatcher.submit(state, camera, state.x - camera.pos.x, state.y - camera.pos.y, state.z - camera.pos.z, new PoseStack(), COLLECTOR);
				closeDraw();
				quads = vertexCount / 4;
			}
			int count = quads > 0 ? drawCount : 0;
			int kept = (int)Native.SET.invokeExact(pixels, vertices, quads, draws, count, log ? 1 : 0);
			sent = count > 0;
			if (log && System.nanoTime() > nextLog) {
				long built = (long)Native.STATS.invokeExact(pixels), cost = (long)Native.COST.invokeExact(pixels);
				System.out.println("[mcopt] GI player model for reflections, " + view + ": " + quads + " quads in " + count
					+ " draws captured" + (kept == 0 && count > 0 ? " (refused natively)" : "") + "; refused: " + outlines
					+ " outline, " + unlisted + " not a model pipeline" + (refusedBy.isEmpty() ? "" : " " + refusedBy) + ", " + drawBudget + " over the draw budget, " + quadBudget
					+ " quads over the quad budget; " + grey + " drawn flat grey for want of a texture; " + bounds(quads)
					+ "; submissions: " + (notes.length() == 0 ? "none" : notes) + "; in GI's entity trace last frame: "
					+ (inLight ? (int)Native.LIGHT_QUADS.invokeExact(pixels) + " quads" : "off") + "; last build " + (built & 0xffffffffL) + " quads in "
					+ (built >>> 32) + " draws (built only while the mirror runs over water), " + (cost >>> 32) + " bytes, "
					+ (cost & 0xffffffffL) + " CPU microseconds");
				nextLog = System.nanoTime() + 1_000_000_000L;
			}
		} catch (Throwable e) {
			throw new IllegalStateException("Could not capture the player model for GI reflections", e);
		}
	}

	/** Where the captured model lies around the camera (blocks; y up): the placement readout of LOG. */
	private static String bounds(int quads) {
		if (quads == 0) return "no geometry";
		float[] lo = {Float.MAX_VALUE, Float.MAX_VALUE, Float.MAX_VALUE}, hi = {-Float.MAX_VALUE, -Float.MAX_VALUE, -Float.MAX_VALUE};
		for (int i = 0; i < quads * 4; i++)
			for (int k = 0; k < 3; k++) {
				float c = MemoryUtil.memGetFloat(vertices + (long)i * STRIDE + 4L * k);
				lo[k] = Math.min(lo[k], c);
				hi[k] = Math.max(hi[k], c);
			}
		return String.format(java.util.Locale.ROOT, "around the camera x %.2f..%.2f, y %.2f..%.2f, z %.2f..%.2f",
			lo[0], hi[0], lo[1], hi[1], lo[2], hi[2]);
	}

	/** The native state went (ShadePixelGi.close); its copy of the model went with it. */
	static void close() {
		sent = false;
	}

	private static void closeDraw() {
		if (!drawActive || vertexCount / 4 == drawStart) return;
		long d = draws + (long)drawCount * DRAW_BYTES;
		MemoryUtil.memPutLong(d, drawTexture);
		MemoryUtil.memPutInt(d + 8, drawStart);
		MemoryUtil.memPutInt(d + 12, vertexCount / 4 - drawStart);
		MemoryUtil.memPutFloat(d + 16, drawCutoff);
		MemoryUtil.memPutInt(d + 20, drawTapped ? 1 : 0);
		drawCount++;
	}

	private static String textureNote;

	/**
	 * Starts quads that sample the render type's texture with its alpha cutoff; false when they cannot be kept. The cutoff
	 * is the entity shadow casters' (EntityCasters.castCutoff), translucent pipelines included: the player's skin is drawn
	 * with entity_translucent, which GI's own entity tracing (tracedCutoff) leaves out, so with that rule nothing was kept.
	 */
	private static boolean use(RenderType type, String what) {
		var own = ((GiRenderTypeAccess)(Object)type).mcopt$giPipeline();
		String pipeline = own == null ? "-" : own.getLocation().toString();
		if (type.isOutline()) { outlines++; note(what, pipeline, "-", "refused: outline"); return false; }
		float cutoff = EntityCasters.castCutoff(pipeline);
		if (cutoff < 0) {
			// For a player in enchanted armour these are the glint overlays (minecraft:pipeline/glint): the same quads again
			// with a scrolling glint texture over the layer below, no geometry of their own.
			unlisted++;
			if (logging) refusedBy.merge(pipeline, 1, Integer::sum);
			note(what, pipeline, "-", pipeline.endsWith("glint") ? "refused: glint overlay" : "refused: not a model pipeline");
			return false;
		}
		long texture = texture(type);
		if (texture == 0) grey++;
		if (drawActive && texture == drawTexture && cutoff == drawCutoff) { note(what, pipeline, textureNote, null); return true; }
		closeDraw();
		if (drawCount == MAX_DRAWS) { drawBudget++; drawActive = false; note(what, pipeline, textureNote, "refused: draw budget"); return false; }
		drawActive = true;
		drawTexture = texture;
		drawCutoff = cutoff;
		drawTapped = EntityCasters.tracedCutoff(pipeline) >= 0; // the entity tap records this pipeline itself
		drawStart = vertexCount / 4;
		note(what, pipeline, textureNote, null);
		return true;
	}

	private static void note(String what, String pipeline, String texture, String refused) {
		if (!logging || what == null || noted++ >= NOTES) return;
		if (notes.length() > 0) notes.append(" | ");
		notes.append(what).append(' ').append(pipeline).append(" texture ").append(texture);
		if (refused != null) notes.append(", ").append(refused);
	}

	/** The render type's Sampler0 as a Metal texture view, or 0 (then textureNote says which step found nothing). */
	private static long texture(RenderType type) {
		Object setup = ((GiRenderTypeAccess)(Object)type).mcopt$giState();
		if (setup == null) { textureNote = "none (no render setup), flat grey"; return 0; }
		java.util.Map<String, Object> textures = ((GiRenderSetupAccess)setup).mcopt$giTextures();
		Object binding = textures == null ? null : textures.get("Sampler0");
		if (binding == null) { textureNote = "none (no Sampler0 binding, has " + (textures == null ? "no map" : textures.keySet()) + "), flat grey"; return 0; }
		Identifier location = ((GiTextureBindingAccess)binding).mcopt$giLocation();
		if (location == null) { textureNote = "none (binding without a location), flat grey"; return 0; }
		var texture = Minecraft.getInstance().getTextureManager().getTexture(location);
		var view = texture == null ? null : texture.textureView();
		long handle = 0;
		try {
			handle = view == null ? 0 : MetalBridge.viewHandle(view);
		} catch (ClassCastException e) {
			textureNote = location + " (not a Metal texture view: " + view.getClass().getSimpleName() + "), flat grey";
			return 0;
		}
		textureNote = handle != 0 ? location.toString() : location + " (" + (texture == null ? "no texture" : view == null ? "no view" : "no handle") + "), flat grey";
		return handle;
	}

	private static boolean reserveQuad() {
		if (vertexCount / 4 >= MAX_QUADS) return false;
		if (vertices == 0 || (long)(vertexCount + 4) * STRIDE > capacity) {
			int next = Math.max(capacity * 2, 1024 * 4 * STRIDE);
			vertices = vertices == 0 ? MemoryUtil.nmemAlloc(next) : MemoryUtil.nmemRealloc(vertices, next);
			if (vertices == 0) throw new OutOfMemoryError("GI player model");
			capacity = next;
		}
		if (draws == 0) draws = MemoryUtil.nmemAlloc((long)MAX_DRAWS * DRAW_BYTES);
		return true;
	}

	/** Writes camera-relative positions, uv and tint (GI_PLAYER_STRIDE layout); light, overlay and normals are not kept. */
	private static final VertexConsumer SINK = new VertexConsumer() {
		private long at = -1;
		private boolean full;

		@Override
		public VertexConsumer addVertex(float x, float y, float z) {
			if (vertexCount % 4 == 0) full = !reserveQuad();
			if (full && vertexCount % 4 == 0 && drawActive) quadBudget++;
			if (full || !drawActive) { at = -1; return this; }
			at = vertices + (long)vertexCount++ * STRIDE;
			MemoryUtil.memPutFloat(at, x);
			MemoryUtil.memPutFloat(at + 4, y);
			MemoryUtil.memPutFloat(at + 8, z);
			MemoryUtil.memPutLong(at + 12, 0);
			MemoryUtil.memPutInt(at + 20, -1);
			return this;
		}

		@Override
		public VertexConsumer setColor(int r, int g, int b, int a) {
			if (at >= 0) MemoryUtil.memPutInt(at + 20, (r & 255) | (g & 255) << 8 | (b & 255) << 16 | (a & 255) << 24);
			return this;
		}

		@Override
		public VertexConsumer setColor(int argb) {
			return setColor(argb >>> 16, argb >>> 8, argb, argb >>> 24);
		}

		@Override
		public VertexConsumer setUv(float u, float v) {
			if (at >= 0) {
				MemoryUtil.memPutFloat(at + 12, u);
				MemoryUtil.memPutFloat(at + 16, v);
			}
			return this;
		}

		@Override public VertexConsumer setUv1(int u, int v) { return this; }
		@Override public VertexConsumer setUv2(int u, int v) { return this; }
		@Override public VertexConsumer setUv3(float u, float v) { return this; }
		@Override public VertexConsumer setNormal(float x, float y, float z) { return this; }
		@Override public VertexConsumer setLineWidth(float width) { return this; }
	};

	private static final QuadInstance ITEM_QUAD = new QuadInstance();

	/** Runs model and item submits at once into SINK, as ModelFeatureRenderer and ItemFeatureRenderer would; the rest is not geometry of the model. */
	private static final SubmitNodeCollector COLLECTOR = new SubmitNodeCollector() {
		@Override public OrderedSubmitNodeCollector order(int order) { return this; }

		@Override
		public <S> void submitModel(Model<? super S> model, S state, PoseStack pose, RenderType type, int light, int overlay,
		                            int tint, UvMapping uv, int outline) {
			if (!use(type, "model " + model.getClass().getSimpleName())) return;
			int before = vertexCount;
			model.setupAnim(state);
			model.renderToBuffer(pose, uv != null ? uv.wrap(SINK) : SINK, light, overlay, tint);
			if (logging && noted <= NOTES) notes.append(" (").append((vertexCount - before) / 4).append(" quads)");
		}

		@Override
		public void submitItem(PoseStack pose, ItemDisplayContext context, int light, int overlay, int outline, int[] tints,
		                       ItemQuads quads, ItemStackRenderState.FoilType foil) {
			RenderType last = null;
			for (BakedQuad quad : quads.all()) {
				BakedQuad.MaterialInfo material = quad.materialInfo();
				RenderType type = material.itemRenderType();
				boolean first = type != last; // one note per render type of the item
				last = type;
				if (!use(type, first ? "item" : null)) continue;
				int layer = material.tintIndex();
				ITEM_QUAD.setColor(layer < 0 || layer >= tints.length ? -1 : tints[layer]);
				SINK.putBakedQuad(pose.last(), quad, ITEM_QUAD);
			}
		}

		@Override public void submitShadow(PoseStack pose, float radius, List<EntityRenderState.ShadowPiece> pieces) {}
		@Override public void submitNameTag(PoseStack pose, Vec3 at, int y, Component text, boolean seeThrough, int light, CameraRenderState camera) {}
		@Override public void submitText(PoseStack pose, float x, float y, FormattedCharSequence text, boolean shadow, Font.DisplayMode mode, int light, int color, int background, int outline) {}
		@Override public void submitTextBackground(PoseStack pose, float x0, float y0, float x1, float y1, int light, Font.DisplayMode mode, int color) {}
		@Override public void submitFlame(PoseStack pose, EntityRenderState state, Quaternionf rotation) {}
		@Override public void submitLeash(PoseStack pose, EntityRenderState.LeashState leash) {}
		@Override public <S> void submitCrumblingOverlay(Model<? super S> model, S state, PoseStack pose, RenderType type, int light, int overlay, int tint, ModelFeatureRenderer.CrumblingOverlay overlayState) {}
		@Override public void submitMovingBlock(PoseStack pose, MovingBlockRenderState block, int light) {}
		@Override public void submitBlockModel(PoseStack pose, RenderType type, List<BlockStateModelPart> parts, int[] tints, int light, int overlay, int outline) {}
		@Override public void submitBreakingBlockModel(PoseStack pose, List<BlockStateModelPart> parts, int progress, boolean flag) {}
		@Override public void submitShapeOutline(PoseStack pose, VoxelShape shape, RenderType type, int color, float width, boolean flag) {}
		@Override public void submitCustomGeometry(PoseStack pose, RenderType type, SubmitNodeCollector.CustomGeometryRenderer renderer) {}
		@Override public void submitQuadParticleGroup(QuadParticleRenderState particles) {}
		@Override public void submitGizmoPrimitives(DrawableGizmoPrimitives.Group group, CameraRenderState camera, boolean flag) {}
	};
}
