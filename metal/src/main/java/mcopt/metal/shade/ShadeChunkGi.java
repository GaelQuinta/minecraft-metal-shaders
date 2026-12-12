// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.shade;

import java.lang.foreign.FunctionDescriptor;
import java.lang.foreign.Linker;
import java.lang.foreign.MemoryLayout;
import java.lang.invoke.MethodHandle;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.util.IdentityHashMap;
import java.util.Locale;
import java.util.Map;
import mcopt.metal.MetalBridge;
import mcopt.metal.own.OwnPalette;
import net.minecraft.client.multiplayer.ClientLevel;
import net.minecraft.core.BlockPos;
import net.minecraft.world.level.BlockGetter;
import net.minecraft.world.level.EmptyBlockGetter;
import net.minecraft.world.level.LightLayer;
import net.minecraft.world.level.block.*;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.level.chunk.LevelChunkSection;
import net.minecraft.world.level.chunk.Palette;
import net.minecraft.world.level.chunk.status.ChunkStatus;
import net.minecraft.world.phys.shapes.BooleanOp;
import net.minecraft.world.phys.shapes.Shapes;
import net.minecraft.world.phys.shapes.VoxelShape;
import org.lwjgl.system.MemoryStack;
import org.lwjgl.system.MemoryUtil;
import static java.lang.foreign.ValueLayout.*;

/** Incrementally snapshots loaded sections. GPU builds publish immutable geometry and its matching origin together. */
final class ShadeChunkGi {
	private static final int CELL_COUNT = 4096, BOX_STRIDE = 32, MAX_BOXES = 16;
	private static final long SCAN_BUDGET_NS = 950_000;
	// A jump that lands outside the published scene (a teleport, a respawn, an ender pearl past the scene's edge): until a
	// scene around the camera is published nothing is traced, and those frames show the raster's light, a flash a few frames
	// long before the traced light returns. Test switch mcopt.shade.ptgi.test.jumpCatchUp (on by default; false: the frames
	// before, read live): on the jump's own frame the scene's centre is read at once and published unthrottled, and the frame
	// waits for its build, so it lands traced; past these caps it falls back to the frames before. The landing frame reads on
	// to the whole scene when it can: a centre alone lacks the lights beyond it (a lamp outside a doorway), whose light would
	// then drop out and come back. Until a scene covers the camera again the reading keeps the larger budget: nothing is
	// traced meanwhile, so the time is the trace's.
	static final String JUMP_CATCH_UP = "mcopt.shade.ptgi.test.jumpCatchUp";
	// A test switch, off by default: sections without swaying plants built from now on prefer intersection speed over build
	// time (MTLAccelerationStructureUsagePreferFastIntersection, macOS 26 and later; mc_gi_fast_intersection). Sections
	// already built keep their structure until they are rebuilt. Property only.
	static final String FAST_INTERSECTION = "mcopt.shade.ptgi.test.fastIntersection";
	private static int fastIntersection = -1;
	private static final long JUMP_SCAN_NS = 36_000_000, JUMP_WAIT_NS = 24_000_000, CATCH_UP_SCAN_NS = 6_000_000;
	private static boolean catchUp, cameraKnown, scanningLit, jobAddsLight, addedLight;
	private static double cameraX, cameraY, cameraZ;
	private static boolean architecture = true, meadow, folded, realModels;
	private static final int MAX_PLANT_QUADS_PER_SECTION = 2048;
	private static int plantFaces;
	// realModels (ShadeGiArchitecture.REAL_MODELS): the baked-model faces one section takes; past this, further models in it
	// keep their shape or outline boxes (logged once).
	private static final int MAX_MODEL_FACES_PER_SECTION = 32768;
	private static int modelFaces;
	private static boolean modelFacesLogged;
	// Boxes of the fallback bodies (ShadeChunkGi.body) in one section: past this, further bodies in it stay out of the scene.
	private static final int MAX_BODY_BOXES_PER_SECTION = 4096;
	private static int bodyBoxes;
	// Glass panes in the section being read, and the sections that held any when last read (panesNear).
	private static int panes;
	private static final Map<Long, Integer> paneSections = new java.util.concurrent.ConcurrentHashMap<>();
	private static final ShadeGiSections sections = new ShadeGiSections();
	private static final ShadeEndColumns endColumns = new ShadeEndColumns();
	private static ShadeEndColumns.Column scanningColumn;
	private static boolean end;
	private static final Map<BlockState, float[]> shapes = new IdentityHashMap<>(), bodies = new IdentityHashMap<>();
	private static final float[] NO_SHAPE = {};
	private static final BlockPos.MutableBlockPos pos = new BlockPos.MutableBlockPos();
	private static final int[] indices = new int[CELL_COUNT];
	private static Palette<BlockState> palette;
	private static final BlockState AIR = Blocks.AIR.defaultBlockState();

	private static long state, scanRevision, nextPublish, nextLog, nextChunkCheck;
	private static int x, y, z, side, jobX, jobY, jobZ, jobSide, cursor, boxCount;
	private static ShadeGiSections.Section scanning;
	private static ByteBuffer cells, boxes;
	private static boolean valid, changed;
	private static float pbrStrength;
	private static float lightStrength;
	private static double scanMs, submitMs, frameTotalMs, framePeakMs;
	private static long frameCount;

	private static final class Native {
		static MethodHandle fn(String name, MemoryLayout result, MemoryLayout... args) {
			return Linker.nativeLinker().downcallHandle(MetalBridge.library().find(name).orElseThrow(), FunctionDescriptor.of(result, args));
		}
		static MethodHandle action(String name, MemoryLayout... args) {
			return Linker.nativeLinker().downcallHandle(MetalBridge.library().find(name).orElseThrow(), FunctionDescriptor.ofVoid(args));
		}
		static final MethodHandle NEW = fn("mc_gi_new", JAVA_LONG, JAVA_LONG, JAVA_LONG, JAVA_INT),
			POLL = fn("mc_gi_poll_publish", JAVA_INT, JAVA_LONG, JAVA_INT),
			DETAIL = fn("mc_gi_details", JAVA_INT, JAVA_LONG, JAVA_LONG, JAVA_INT, JAVA_LONG, JAVA_INT),
			MODELS = fn("mc_gi_model_registry", JAVA_INT, JAVA_LONG, JAVA_LONG, JAVA_INT),
			PUT = fn("mc_gi_chunk_put_models", JAVA_INT, JAVA_LONG, JAVA_INT, JAVA_INT, JAVA_INT, JAVA_LONG, JAVA_LONG, JAVA_INT, JAVA_LONG, JAVA_INT),
			SUBMIT = fn("mc_gi_chunks_submit", JAVA_INT, JAVA_LONG, JAVA_LONG),
			FREE = action("mc_gi_free", JAVA_LONG),
			TRIM = action("mc_gi_chunks_trim", JAVA_LONG, JAVA_INT, JAVA_INT, JAVA_INT, JAVA_INT),
			STATS = action("mc_gi_chunks_stats", JAVA_LONG, JAVA_LONG),
			FAST_INTERSECTION = fn("mc_gi_fast_intersection", JAVA_INT, JAVA_LONG, JAVA_INT);
	}

	private static int uploadedDetails = -1, uploadedPixels = -1, uploadedModels = -1;

	static synchronized void blockChanged(int x, int y, int z) {
		sections.refresh(x>>4, y>>4, z>>4, true);
		if (end) endColumns.blockChanged(x,y,z);
	}
	static synchronized void skyChanged(int x, int y, int z) { sections.refresh(x, y, z, true); }
	static synchronized void sectionChanged(int x, int y, int z) {
		sections.refresh(x,y,z,false);
		if (end) endColumns.sectionChanged(x,y,z);
	}

	static synchronized void close() {
		valid = changed = catchUp = cameraKnown = false;
		paneSections.clear();
		sections.clear();
		endColumns.clear();
		scanningColumn = null;
		end = false;
		shapes.clear();
		bodies.clear();
		scanning = null;
		palette = null;
		nextPublish = nextLog = nextChunkCheck = 0;
		uploadedDetails = uploadedPixels = uploadedModels = fastIntersection = -1;
		side = 0;
		scanMs = frameTotalMs = framePeakMs = 0;
		frameCount = 0;
		if (state != 0) {
			try { Native.FREE.invokeExact(state); }
			catch (Throwable e) { throw new IllegalStateException("Cannot release the GI scene", e); }
			state = 0;
		}
		if (cells != null) { MemoryUtil.memFree(cells); cells = null; }
		if (boxes != null) { MemoryUtil.memFree(boxes); boxes = null; }
		ShadeGiMaterials.clear();
	}

	static synchronized void frame(long ctx, ClientLevel level, ShadeFrame frame) throws Throwable {
		long start = System.nanoTime();
		if (state == 0) {
			try (MemoryStack stack = MemoryStack.stackPush()) {
				long err = stack.ncalloc(1, 1, 4096);
				state = (long) Native.NEW.invokeExact(ctx, err, 4096);
				if (state == 0) throw new IllegalStateException(MemoryUtil.memUTF8(err));
			}
			cells = MemoryUtil.memAlloc(CELL_COUNT * ShadeGiMaterials.STRIDE).order(ByteOrder.LITTLE_ENDIAN);
			boxes = MemoryUtil.memAlloc(CELL_COUNT * MAX_BOXES * BOX_STRIDE).order(ByteOrder.LITTLE_ENDIAN);
		}
		ShadeGiPbr.prepare();
		ShadeGiEmission.sync();
		if (ShadeGiMaterials.reloadChanged()) {
			// Retire all sections before recycling texture IDs. In-flight GPU work retains its own buffers.
			close();
			return;
		}
		float strength = Live.f("mcopt.shade.ptgi.lightStrength", 1, 0, 4);
		float emission = ShadePbr.strength("emission");
		boolean waterChanged = ShadeGiMaterials.updateWater();
		boolean lampsChanged = ShadeGiMaterials.updateLamps(frame);
		boolean captureModels = Live.b("mcopt.shade.ptgi.architecturalModels", true);
		boolean real = Live.b(ShadeGiArchitecture.REAL_MODELS, false);
		if (real != realModels) {
			// Its templates hold tilted quads only with it on: the scene and every baked template start anew.
			realModels = real;
			close();
			return;
		}
		boolean foldPlants = Live.b("mcopt.shade.ptgi.meadowPairs", true);
		boolean capturePlants = Live.b(ShadeGiArchitecture.PLANT_KEY, false);
		boolean dimensionLights = GiDimensions.updateLights(); // the switch's placed light colours
		boolean glassChanged = ShadeGiMaterials.updateGlass(); // look.glassTint
		if (glassChanged || dimensionLights ||capturePlants != meadow || (capturePlants && foldPlants != folded) || lightStrength != strength ||
			pbrStrength != emission || waterChanged || lampsChanged || captureModels != architecture || real != realModels) {
			architecture = captureModels;
			realModels = real;
			meadow = capturePlants;
			folded = foldPlants;
			lightStrength = strength;
			pbrStrength = emission;
			sections.invalidate();
		}
		int range = switch (Live.i("mcopt.shade.ptgi.range", 64)) {
			case 32 -> 32;
			case 96 -> 96;
			default -> 64;
		};
		end = frame.dimension == ShadeFrame.DIM_END;
		boolean moved = sections.move(frame.cameraX, frame.cameraY, frame.cameraZ, range);
		if (end) {
			if (moved) endColumns.trim(sections);
			endColumns.refresh(sections);
		}
		if (moved) {
			Native.TRIM.invokeExact(state, sections.x/16, sections.y/16, sections.z/16, sections.side/16);
			changed = true;
			if (scanning != null && !sections.contains(scanning)) scanning = null;
		}
		// getChunk(..., false) never generates or requests chunks. Also catch unload/reload at the same coordinate.
		if (moved || start >= nextChunkCheck) {
			nextChunkCheck = start + 100_000_000L;
			for (var s : sections.entries()) sections.loaded(s, level.getChunkSource().getChunk(s.key.x(), s.key.z(), ChunkStatus.FULL, false));
		}
		// A jump: more than 4 blocks since the last frame, as ShadePixelGi's history reset counts one.
		double jx = frame.cameraX - cameraX, jy = frame.cameraY - cameraY, jz = frame.cameraZ - cameraZ;
		boolean jumped = cameraKnown && jx*jx + jy*jy + jz*jz > 16;
		cameraX = frame.cameraX; cameraY = frame.cameraY; cameraZ = frame.cameraZ; cameraKnown = true;
		int result = (int) Native.POLL.invokeExact(state, 1);
		if (result < 0) throw new IllegalStateException("Metal acceleration-structure build failed");
		if (result == 1) accept(frame);
		else if (valid) valid = covers(frame);
		boolean catchUpOn = Live.b(JUMP_CATCH_UP, true);
		boolean landing = catchUpOn && jumped && !valid && side > 0;
		catchUp = catchUpOn && !valid && (catchUp || landing);
		long budget = landing ? JUMP_SCAN_NS : catchUp ? CATCH_UP_SCAN_NS : SCAN_BUDGET_NS;
		if (landing && result == 0) {
			// A build of the scene left behind is still running: the new one can start only after it.
			result = await(System.nanoTime() + JUMP_WAIT_NS);
			if (result == 1) accept(frame);
		}

		// Preserve the last coherent scene while building edits. Successive edits cannot starve publication.
		if (scanning != null && scanning.version != scanRevision) { sections.enqueue(scanning); scanning = null; }
		long scanStart = System.nanoTime();
		while (System.nanoTime() - scanStart < budget) {
			if (landing && scanning == null && sections.ready()) break; // (the frame waits: no more than the scene needs)
			if (scanning == null && !startSection(level)) break;
			if (!scanSection(level, scanStart, budget)) break;
			uploadSection();
		}
		scanMs += (System.nanoTime()-scanStart)/1e6;

		long now = System.nanoTime();
		if (changed && result != 0 && (now >= nextPublish || catchUp)) {
			int desired = 0;
			if (sections.ready()) desired = sections.side;
			else if (sections.side > 64 && (!valid || side < 64) && sections.centerReady(64)) desired = 64;
			else if (!valid && sections.centerReady(32)) desired = 32;
			if (desired != 0) {
				publish(desired, now);
				if (landing && await(now + JUMP_WAIT_NS) == 1) accept(frame);
				if (valid) catchUp = false;
			}
		}
		if (valid) {
			ByteBuffer look = ShadeBindings.currentLook().order(ByteOrder.LITTLE_ENDIAN);
			look.putFloat(ShadeLook.GI_SCENE, (float)(x-frame.cameraX)).putFloat(ShadeLook.GI_SCENE+4, (float)(y-frame.cameraY))
				.putFloat(ShadeLook.GI_SCENE+8, (float)(z-frame.cameraZ)).putFloat(ShadeLook.GI_SCENE+12, side);
		}
		if (Live.b("mcopt.shade.ptgi.timings", false)) logTimings(start);
	}

	/** The build polled last is the published scene now. */
	private static void accept(ShadeFrame frame) {
		x = jobX; y = jobY; z = jobZ; side = jobSide;
		addedLight = jobAddsLight;
		valid = covers(frame);
	}

	private static boolean covers(ShadeFrame frame) {
		return frame.cameraX >= x+2 && frame.cameraX <= x+side-2 && frame.cameraY >= y+2 && frame.cameraY <= y+side-2
			&& frame.cameraZ >= z+2 && frame.cameraZ <= z+side-2;
	}

	/** Polls the scene's build until it is published (1), nothing is building (2) or the deadline passes (0). */
	private static int await(long deadline) throws Throwable {
		int result;
		while ((result = (int) Native.POLL.invokeExact(state, 1)) == 0 && System.nanoTime() < deadline)
			java.util.concurrent.locks.LockSupport.parkNanos(100_000L);
		if (result < 0) throw new IllegalStateException("Metal acceleration-structure build failed");
		return result;
	}

	private static boolean startSection(ClientLevel level) {
		scanning = sections.take();
		if (scanning == null) return false;
		scanRevision = scanning.version;
		scanningColumn = end && scanning.chunk != null ? endColumns.get(scanning.chunk,scanning.key.x(),scanning.key.z()) : null;
		cursor = boxCount = plantFaces = modelFaces = bodyBoxes = panes = 0;
		scanningLit = false;
		MemoryUtil.memSet(cells, 0);
		int index = scanning.key.y() - level.getMinSectionY();
		LevelChunkSection section = scanning.chunk == null || index < 0 || index >= level.getSectionsCount() ? null : scanning.chunk.getSection(index);
		palette = section == null || section.hasOnlyAir() ? null : OwnPalette.unpack(section.getStates(), indices);
		return true;
	}

	private static boolean scanSection(ClientLevel level, long scanStart, long budget) {
		int ox = scanning.key.x()*16, oy = scanning.key.y()*16, oz = scanning.key.z()*16;
		boolean missing = scanning.chunk == null || (!end && oy < level.getMinY()), above = oy > level.getMaxY();
		do {
			// GPU cells are ordered z/y/x; the Minecraft block palette is ordered y/z/x.
			int lx = cursor & 15, ly = cursor>>4 & 15, lz = cursor>>8;
			BlockState block = palette == null ? AIR : palette.valueFor(indices[(ly<<8) | (lz<<4) | lx]);
			pos.set(ox+lx, oy+ly, oz+lz);
			var model = (!architecture && !meadow) || block.isSolidRender() || block.isAir()
							? null
							: ShadeGiArchitecture.get(block, pos, level, architecture, meadow, realModels);
			boolean modeled = model != null && model.count() > 0;
			if (modeled && model.plant()) {
				modeled = plantFaces + model.count() <= MAX_PLANT_QUADS_PER_SECTION;
				if (modeled)
					plantFaces += model.count();
			} else if (modeled && (realModels || ShadeGiArchitecture.walkThrough(block))) {
				modeled = modelFaces + model.count() <= MAX_MODEL_FACES_PER_SECTION;
				if (modeled)
					modelFaces += model.count();
				else if (!modelFacesLogged) {
					modelFacesLogged = true;
					System.out.println("[mcopt] PTGI real models: a section holds more than " + MAX_MODEL_FACES_PER_SECTION +
						" model faces; the rest of its models keep their outline boxes");
				}
			}
			float[] shape = modeled ? NO_SHAPE : shape(block, level, pos);
			float sx = 0, sy = 0, sz = 0;
			boolean bodied = false;
			if (!modeled && shape.length == 0) {
				float[] body = body(block, realModels && architecture);
				if (body.length > 0 && bodyBoxes + body.length/6 <= MAX_BODY_BOXES_PER_SECTION) {
					shape = body;
					bodied = true;
					bodyBoxes += body.length/6;
					if (block.hasOffsetFunction()) {
						var o = block.getOffset(pos);
						sx = (float)o.x; sy = (float)o.y; sz = (float)o.z;
					}
				}
			}
			int solid = above ? 0 : missing ? -1 : block.isSolidRender() ? 1 : ShadeGiMaterials.leaf(block) ? 3 :
				modeled || shape.length > 0 ? 2 : 0;
			int off = cursor * ShadeGiMaterials.STRIDE;
			cells.putFloat(off+12, solid);
			cells.putFloat(off+16, scanningColumn != null ? scanningColumn.visibility(lx,oy+ly,lz) :
				above && !end ? 1f : missing ? 0f : level.getBrightness(LightLayer.SKY, pos)/15f);
			cells.putFloat(off+20, missing && !above ? -1 : ShadeGiSurfaces.encode(Block.getId(block), ShadeGiSurfaces.of(block), block.emissiveRendering()));
			if (block.getLightEmission() != 0) scanningLit = true;
			if (solid > 0 || block.getLightEmission() != 0) ShadeGiMaterials.write(cells, off, block, level, pos, solid > 0, lightStrength, pbrStrength);
			if (solid == 2 && modeled) {
				cells.putFloat(off + 24, -(model.first() + 1)).putFloat(off + 28, model.count());
				if (model.plant()) {
					ShadeGiMaterials.writePlant(cells, off, block, level, pos, model.tint());
					cells.putFloat(off + 76, folded ? 1 : 0);
				}
			}
			if (solid == 2) ShadeGiMaterials.writeWaterloggedModel(cells, off, block, level, pos);
			// A fallback body is marked sky.w -1 (giFallbackBody, ptgi.metal) where nothing else uses sky.w (an emission mask's
			// scale): its outline boxes stop traced light, but its visible faces keep the raster's light as far as the traced
			// light beside them supports it (giBodyFaces) and a surface inside its boxes traces from outside them.
			// A body that is one box over its whole cell from the floor up (a dirt path, farmland, a campfire, a bed, a
			// stonecutter) is its model's own shape: an ordinary receiver, traced like a slab, and no mark.
			if (bodied && !floorSlab(shape) && cells.getFloat(off + 28) == 0 && cells.getFloat(off + 140) <= 0) cells.putFloat(off + 28, -1);
			else if (ShadeGiMaterials.water(block)) ShadeGiMaterials.writeWater(cells, off, block, level, pos);
			else if (solid == 0 && !block.isAir()) {
				ShadeGiMaterials.writeGlass(cells, off, block, level, pos);
				if (ShadeGiMaterials.glassKind(block) != 0) panes++;
			}
			if (solid == 2) for (int i=0; i<shape.length; i+=6) {
				int b = boxCount++ * BOX_STRIDE;
				boxes.putFloat(b, lx+inside(shape[i]+sx)).putFloat(b+4, ly+inside(shape[i+1]+sy)).putFloat(b+8, lz+inside(shape[i+2]+sz)).putFloat(b+12, cursor);
				boxes.putFloat(b+16, lx+inside(shape[i+3]+sx)).putFloat(b+20, ly+inside(shape[i+4]+sy)).putFloat(b+24, lz+inside(shape[i+5]+sz)).putFloat(b+28, 0);
			}
			cursor++;
		} while (cursor < CELL_COUNT && ((cursor & 31) != 0 || System.nanoTime()-scanStart < budget));
		return cursor == CELL_COUNT;
	}

	private static void uploadSection() throws Throwable {
		if (uploadedDetails != ShadeGiTextures.count() || uploadedPixels != ShadeGiTextures.pixels()) {
			int ok = (int) Native.DETAIL.invokeExact(state, ShadeGiTextures.materialsAddress(), ShadeGiTextures.count(), ShadeGiTextures.pixelsAddress(), ShadeGiTextures.pixels());
			if (ok == 0) throw new IllegalStateException("Could not upload GI material textures");
			uploadedDetails = ShadeGiTextures.count(); uploadedPixels = ShadeGiTextures.pixels();
		}
		int fast = Live.b(FAST_INTERSECTION, false) ? 1 : 0;
		if (fast != fastIntersection) {
			int available = (int) Native.FAST_INTERSECTION.invokeExact(state, fast);
			fastIntersection = fast;
		}
		var key = scanning.key;
		int put = (int) Native.PUT.invokeExact(state, key.x(), key.y(), key.z(), MemoryUtil.memAddress(cells), MemoryUtil.memAddress(boxes), boxCount, ShadeGiArchitecture.address(), ShadeGiArchitecture.count());
		if (put == 0) throw new IllegalStateException("Could not build GI section " + key);
		changed |= put == 1;
		long paneKey = BlockPos.asLong(key.x(), key.y(), key.z());
		if (panes > 0) paneSections.put(paneKey, panes);
		else paneSections.remove(paneKey);
		scanning.lit = scanningLit;
		sections.completed(scanning);
		scanning = null;
		palette = null;
	}

	private static void publish(int desiredSide, long now) throws Throwable {
		try (MemoryStack stack = MemoryStack.stackPush()) {
			int inset = (sections.side - desiredSide)/2;
			jobX = sections.x+inset; jobY = sections.y+inset; jobZ = sections.z+inset; jobSide = desiredSide;
			jobAddsLight = sections.litBeyond(jobX, jobY, jobZ, jobSide, x, y, z, valid || side > 0 ? side : 0);
			ByteBuffer params = stack.calloc(80).order(ByteOrder.LITTLE_ENDIAN);
			params.putInt(48, desiredSide).putInt(64, jobX).putInt(68, jobY).putInt(72, jobZ);
			long t = System.nanoTime();
			int models = ShadeGiArchitecture.count();
			if (uploadedModels != models) {
				int copied = (int) Native.MODELS.invokeExact(state, ShadeGiArchitecture.address(), models);
				if (copied != 0) uploadedModels = models;
			}
			int ok = (int) Native.SUBMIT.invokeExact(state, MemoryUtil.memAddress(params));
			submitMs = (System.nanoTime()-t)/1e6;
			if (ok == 0) throw new IllegalStateException("Could not submit GI scene");
			changed = desiredSide != sections.side;
			nextPublish = now + 100_000_000L;
		}
	}

	static float[] shape(BlockState state, BlockGetter level, BlockPos pos) {
		if (state.isSolidRender() || state.isAir()) return NO_SHAPE;
		Block b = state.getBlock();
		if (!(b instanceof SlabBlock || b instanceof StairBlock || b instanceof WallBlock || b instanceof FenceBlock ||
			b instanceof FenceGateBlock || b instanceof DoorBlock || b instanceof TrapDoorBlock)) return NO_SHAPE;
		return shapes.computeIfAbsent(state, s -> boxes(s.getShape(level, pos)));
	}

	/**
	 * The fallback for every other block with a body: the boxes of its outline shape, so a wall of chests or beds, an anvil,
	 * a hopper, a cauldron, a path block or another mod's furniture occludes and bounces light like the slabs above. Read
	 * once per state, in the empty world at the origin with the random offset taken out (a pointed dripstone's or bamboo's
	 * offset is added back per cell), so the cache holds for every position. The material is the model's, as for the
	 * shapes above (ShadeGiMaterials.write). Out, as before: blocks a player walks through (flowers, signs, banners, rails,
	 * redstone dust, levers: no collision shape, and their outlines are selection boxes, not their bodies; those with a model of
	 * their own, ShadeGiArchitecture.walkThrough, are traced as that model instead), light sources
	 * (a non-cube emitter's light is a point at its cell's centre, which its own box would hide), liquids, a non-cube
	 * block with no model in the terrain (barriers, moving pistons), see-through full cubes (glass, ice, leaves, grates,
	 * spawners, slime and honey: a full outline on a block that does not occlude; closed shulker boxes are kept), bars and
	 * panes (any cross-connecting block but the fences above, which covers another mod's panes; also anything tagged c:glass_panes, and a glass-sounding block that does not occlude, such as another mod's glass slab), chains (two
	 * crossed see-through planes: the solid 3/16 column of their outline, lit by the lantern hanging under it, put a dark
	 * plate with a bright centre on the ceiling, where the chain itself casts next to nothing), rooted plants (the meadow models), the blocks ShadeGiArchitecture models (they keep its switch; with realModels one whose model was not baked takes its body, body(state, true)), and shapes
	 * of more than MAX_BOXES boxes in both outline and collision. Always on with path tracing, as the shapes above are:
	 * it is occlusion, not detail.
	 */
	static float[] body(BlockState state) {
		return body(state, false);
	}
	/** realModels: a block of ShadeGiArchitecture.supports() whose model was not baked takes its body as any other. */
	static float[] body(BlockState state, boolean realModels) {
		if (state.isSolidRender() || state.isAir() || (!realModels && ShadeGiArchitecture.supports(state))) return NO_SHAPE;
		return bodies.computeIfAbsent(state, ShadeChunkGi::outline);
	}
	// Another mod's block whose shape reads the world (a block entity, a neighbour) can throw in the empty world: no body for
	// that state, tried once, rather than an exception that would stop path tracing whenever the block is in range.
	private static float[] outline(BlockState s) {
		try {
			return outlineBoxes(s);
		} catch (RuntimeException needsWorld) {
			return NO_SHAPE;
		}
	}
	private static float[] outlineBoxes(BlockState s) {
		Block b = s.getBlock();
		BlockGetter empty = EmptyBlockGetter.INSTANCE;
		if (b instanceof LiquidBlock || b instanceof CrossCollisionBlock || b instanceof ChainBlock || b instanceof LeavesBlock || s.getLightEmission() > 0 ||
			s.getRenderShape() != RenderShape.MODEL || ShadeFoliage.rootedPlant(s) ||
			glassLike(s)) return NO_SHAPE;
		VoxelShape collision = s.getCollisionShape(empty, BlockPos.ZERO), outline = s.getShape(empty, BlockPos.ZERO);
		if (collision.isEmpty() || outline.isEmpty() ||
			(Block.isShapeFullBlock(outline) && !s.canOcclude() && !(b instanceof ShulkerBoxBlock))) return NO_SHAPE;
		float[] boxes = boxes(inCell(s, outline));
		// A finely stepped outline (a lectern's slanted desk) keeps its coarser collision boxes instead.
		return boxes.length > 0 ? boxes : boxes(inCell(s, collision));
	}
	// Another mod's glass that is not a full cube (a glass slab, a pane that is no cross-connecting block): see-through, no body.
	static boolean glassLike(BlockState s) {
		return (!s.canOcclude() && s.getSoundType() == SoundType.GLASS) || s.is(ShadeGiMaterials.GLASS_PANES);
	}
	// Without the random offset and cut to the block's own cell (a piston head's arm reaches into its base).
	private static VoxelShape inCell(BlockState s, VoxelShape shape) {
		if (s.hasOffsetFunction()) {
			var o = s.getOffset(BlockPos.ZERO);
			shape = shape.move(-o.x, -o.y, -o.z);
		}
		return Shapes.join(shape, Shapes.block(), BooleanOp.AND);
	}
	private static float[] boxes(VoxelShape shape) {
		var boxes = shape.toAabbs();
		if (boxes.size() > MAX_BOXES) return NO_SHAPE;
		float[] out = new float[boxes.size()*6];
		int i = 0;
		for (var box : boxes) {
			if (box.minX < 0 || box.minY < 0 || box.minZ < 0 || box.maxX > 1 || box.maxY > 1 || box.maxZ > 1) return NO_SHAPE;
			out[i++] = (float)box.minX; out[i++] = (float)box.minY; out[i++] = (float)box.minZ;
			out[i++] = (float)box.maxX; out[i++] = (float)box.maxY; out[i++] = (float)box.maxZ;
		}
		return out;
	}
	// One box over the whole cell from its floor up: x and z 0 to 1, y from 0.
	static boolean floorSlab(float[] boxes) {
		return boxes.length == 6 && boxes[0] == 0 && boxes[1] == 0 && boxes[2] == 0 && boxes[3] == 1 && boxes[5] == 1;
	}
	// A body's random offset keeps its boxes inside the cell. For the shapes above the offset is zero and this changes nothing.
	private static float inside(float v) { return Math.clamp(v, 0f, 1f); }

	private static void logTimings(long start) throws Throwable {
		double ms = (System.nanoTime()-start)/1e6;
		frameTotalMs += ms; framePeakMs = Math.max(framePeakMs, ms); frameCount++;
		if (start < nextLog) return;
		nextLog = start + 5_000_000_000L;
		try (MemoryStack stack = MemoryStack.stackPush()) {
			long stats = stack.ncalloc(8, 7, 8);
			Native.STATS.invokeExact(state, stats);
			System.out.printf(Locale.ROOT,"[mcopt] PTGI %s: %.0f cached sections, %.0f changed builds, %.0f unchanged refreshes; scan %.2f ms total, enqueue %.2f ms CPU / %.2f ms GPU, %.1f MiB resources, prepare %.2f ms off-thread; frame update CPU %.3f mean / %.3f peak ms%n",
				status(), MemoryUtil.memGetDouble(stats), MemoryUtil.memGetDouble(stats+8), MemoryUtil.memGetDouble(stats+16), scanMs, submitMs,
				MemoryUtil.memGetDouble(stats+24), MemoryUtil.memGetDouble(stats+40)/(1024*1024), MemoryUtil.memGetDouble(stats+48), frameTotalMs/frameCount, framePeakMs);
		}
		scanMs = frameTotalMs = framePeakMs = 0; frameCount = 0;
	}

	/**
	 * Whether a section within `reach` blocks of the camera (on every axis) held a glass pane when it was last read: the
	 * light volume for panes (mcopt.shade.ptgi.test.paneLight, ShadePixelGi) runs only then. A pane reads it out to 8 blocks
	 * (giTranslucentFaceLight); a wider reach lets the volume warm up before one comes that close.
	 */
	static boolean panesNear(double cameraX, double cameraY, double cameraZ, int reach) {
		if (paneSections.isEmpty()) return false;
		int x0 = (int) Math.floor(cameraX - reach) >> 4, x1 = (int) Math.floor(cameraX + reach) >> 4;
		int y0 = (int) Math.floor(cameraY - reach) >> 4, y1 = (int) Math.floor(cameraY + reach) >> 4;
		int z0 = (int) Math.floor(cameraZ - reach) >> 4, z1 = (int) Math.floor(cameraZ + reach) >> 4;
		for (int sx = x0; sx <= x1; sx++)
			for (int sy = y0; sy <= y1; sy++)
				for (int sz = z0; sz <= z1; sz++)
					if (paneSections.containsKey(BlockPos.asLong(sx, sy, sz))) return true;
		return false;
	}
	static boolean ready() { return valid; }
	/**
	 * The scene is still being built (GiBudget holds still meanwhile): none published yet, not every section of the full width
	 * read, the published scene narrower than the full width, or more than a few sections waiting for a rebuild.
	 */
	static synchronized boolean loading() {
		return state == 0 || !valid || !sections.ready() || side != sections.side || sections.backlog() > 8;
	}
	static long handle() { return state; }
	static int originX() { return x; }
	static int originY() { return y; }
	static int originZ() { return z; }
	static int size() { return side; }
	/** The published scene holds a block that gives light outside the scene published before it (ShadePixelGi keepOnGrowth). */
	static boolean addedLight() { return addedLight; }
	static String status() { return valid ? side+"-block scene" : "loading "+sections.initialized()+"/"+sections.entries().size()+" sections"; }
	private ShadeChunkGi() {}
}
