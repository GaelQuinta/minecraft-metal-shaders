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
package mcopt.metal.shade;

import java.lang.foreign.FunctionDescriptor;
import java.lang.foreign.Linker;
import java.lang.foreign.MemoryLayout;
import java.lang.invoke.MethodHandle;
import mcopt.metal.MetalBridge;

import static java.lang.foreign.ValueLayout.JAVA_INT;
import static java.lang.foreign.ValueLayout.JAVA_LONG;

/** Downcalls into native/mcshade.m (linked into libmcmetal with the backend; pointers cross as longs, like Native). */
final class ShadeNative {
	private static final Linker LINKER = Linker.nativeLinker();
	private static final MethodHandle NEW = fn("mc_shade_new", false, JAVA_LONG, JAVA_LONG);
	private static final MethodHandle DUMMY_SHADOW = fn("mc_shade_dummy_shadow", true, JAVA_LONG, JAVA_LONG);
	private static final MethodHandle COMPARE_SAMPLER = fn("mc_shade_compare_sampler", true, JAVA_LONG, JAVA_LONG);
	private static final MethodHandle SET = fn("mc_shade_set", true, null, JAVA_LONG, JAVA_LONG, JAVA_LONG, JAVA_LONG);
	private static final MethodHandle BIND = fn("mc_shade_bind", true, null, JAVA_LONG);
	private static final MethodHandle REOPEN_HOOK = fn("mc_shade_reopen_hook", true, null, JAVA_INT); // mcopt 0.3 port
	private static final MethodHandle LUT_INIT = fn("mc_shade_lut_init", false, JAVA_INT, JAVA_LONG, JAVA_LONG, JAVA_LONG, JAVA_INT, JAVA_INT, JAVA_LONG, JAVA_INT);
	private static final MethodHandle LUT_RENDER = fn("mc_shade_lut_render", false, null, JAVA_LONG, JAVA_LONG);
	private static final MethodHandle LUT_TEXTURE = fn("mc_shade_lut_texture", true, JAVA_LONG, JAVA_LONG);
	// (1.2.7) waving foliage (mcown.m)
	private static final MethodHandle SWAY_FRAME = fn("mco_sway_frame", true, null, JAVA_LONG);
	private static final MethodHandle SWAY_CLASSES = fn("mco_sway_classes", false, null, JAVA_LONG);
	// 3D generated grass blades (mcgrass.m, ShadeGrass)
	private static final MethodHandle GRASS_NEW = fn("mc_grass_new", false, JAVA_LONG, JAVA_LONG);
	private static final MethodHandle GRASS_INIT = fn("mc_grass_init", false, JAVA_INT, JAVA_LONG, JAVA_LONG, JAVA_LONG, JAVA_INT, JAVA_LONG, JAVA_INT);
	private static final MethodHandle GRASS_DRAW = fn("mc_grass_draw", false, JAVA_INT, JAVA_LONG, JAVA_LONG, JAVA_LONG, JAVA_LONG, JAVA_INT, JAVA_INT,
		JAVA_LONG, JAVA_INT, JAVA_LONG, JAVA_INT, JAVA_LONG, JAVA_INT,
		JAVA_INT, JAVA_INT, JAVA_INT, JAVA_INT, JAVA_INT,
		JAVA_INT, JAVA_INT, JAVA_INT, JAVA_INT,
		JAVA_INT, JAVA_INT, JAVA_INT, JAVA_INT);
	// 3D short and tall grass (mcgrass.m, ShadePlants)
	private static final MethodHandle PLANTS_NEW = fn("mc_plants_new", false, JAVA_LONG, JAVA_LONG);
	private static final MethodHandle PLANTS_INIT = fn("mc_plants_init", false, JAVA_INT, JAVA_LONG, JAVA_LONG, JAVA_LONG, JAVA_INT, JAVA_LONG, JAVA_INT);
	private static final MethodHandle PLANTS_ASSETS = fn("mc_plants_assets", false, JAVA_INT, JAVA_LONG, JAVA_LONG, JAVA_LONG, JAVA_INT, JAVA_LONG, JAVA_INT);
	private static final MethodHandle PLANTS_DRAW = fn("mc_plants_draw", false, JAVA_INT, JAVA_LONG, JAVA_LONG, JAVA_LONG, JAVA_LONG, JAVA_INT, JAVA_INT,
		JAVA_LONG, JAVA_INT, JAVA_LONG, JAVA_INT, JAVA_LONG, JAVA_INT, JAVA_LONG, JAVA_INT);
	// M2
	private static final MethodHandle SET_M2 = fn("mc_shade_set_m2", true, null, JAVA_LONG, JAVA_LONG, JAVA_LONG, JAVA_LONG);
	private static final MethodHandle RESOURCE = fn("mc_shade_resource", true, null, JAVA_INT, JAVA_LONG);
	private static final MethodHandle RESOURCES_ADVANCE = fn("mc_shade_resources_advance", true, null, JAVA_INT);
	private static final MethodHandle LIBRARY = fn("mc_shade_library", false, JAVA_LONG, JAVA_LONG, JAVA_LONG, JAVA_LONG, JAVA_INT);
	private static final MethodHandle PSO = fn("mc_shade_pso", false, JAVA_LONG, JAVA_LONG, JAVA_LONG, JAVA_LONG, JAVA_LONG, JAVA_INT, JAVA_INT, JAVA_LONG, JAVA_INT);
	private static final MethodHandle CPSO = fn("mc_shade_cpso", false, JAVA_LONG, JAVA_LONG, JAVA_LONG, JAVA_LONG, JAVA_LONG, JAVA_INT);
	private static final MethodHandle TEXTURE = fn("mc_shade_texture", false, JAVA_LONG, JAVA_LONG, JAVA_INT, JAVA_INT, JAVA_INT, JAVA_INT, JAVA_LONG);
	private static final MethodHandle BUFFER = fn("mc_shade_buffer", false, JAVA_LONG, JAVA_LONG, JAVA_LONG);
	private static final MethodHandle PASS = fn("mc_shade_pass", false, null, JAVA_LONG, JAVA_LONG, JAVA_LONG, JAVA_INT, JAVA_LONG, JAVA_INT, JAVA_LONG, JAVA_INT, JAVA_LONG);
	private static final MethodHandle AO_TEXTURE = fn("mc_shade_ao_texture", false, JAVA_LONG, JAVA_LONG, JAVA_INT, JAVA_INT, JAVA_INT);
	private static final MethodHandle AO = fn("mc_shade_ao", false, JAVA_INT, JAVA_LONG, JAVA_LONG, JAVA_LONG, JAVA_LONG, JAVA_LONG,
		JAVA_LONG, JAVA_LONG, JAVA_LONG, JAVA_LONG, JAVA_LONG, JAVA_LONG, JAVA_LONG, JAVA_LONG, JAVA_LONG, JAVA_LONG, JAVA_INT);
	private static final MethodHandle PASS_PLAIN = fn("mc_shade_pass_plain", false, null, JAVA_LONG, JAVA_LONG, JAVA_LONG, JAVA_INT, JAVA_LONG, JAVA_INT, JAVA_LONG, JAVA_INT, JAVA_INT, JAVA_LONG);
	private static final MethodHandle EXPOSURE_RUN = fn("mc_shade_exposure_run", false, null, JAVA_LONG, JAVA_LONG, JAVA_LONG, JAVA_LONG);
	private static final MethodHandle DISPATCH = fn("mc_shade_dispatch", false, null, JAVA_LONG, JAVA_LONG, JAVA_INT, JAVA_INT, JAVA_INT, JAVA_INT, JAVA_LONG, JAVA_INT, JAVA_LONG, JAVA_INT, JAVA_LONG);
	private static final MethodHandle BAKE = fn("mc_shade_bake", false, null, JAVA_LONG, JAVA_LONG, JAVA_LONG);
	private static final MethodHandle TEX_W = fn("mc_shade_texture_width", true, JAVA_INT, JAVA_LONG);
	private static final MethodHandle TEX_H = fn("mc_shade_texture_height", true, JAVA_INT, JAVA_LONG);
	private static final MethodHandle TEX_FORMAT = fn("mc_shade_texture_format", true, JAVA_INT, JAVA_LONG);
	// parallel compile (native/mccompile.m, ShadeCompile)
	private static final MethodHandle COMPILE_SETUP = fn("mc_compile_setup", false, JAVA_INT, JAVA_LONG, JAVA_INT);
	private static final MethodHandle COMPILE_THREAD_QOS = fn("mc_compile_thread_qos", false, JAVA_INT, JAVA_INT);
	// (1.2.6, PBR) CPU-filled RGBA8 textures with mips (ShadePbr)
	private static final MethodHandle TEX_CPU = fn("mc_shade_texture_cpu", false, JAVA_LONG, JAVA_LONG, JAVA_INT, JAVA_INT, JAVA_INT, JAVA_LONG);
	private static final MethodHandle TEX_UPLOAD = fn("mc_shade_texture_upload", false, null, JAVA_LONG, JAVA_INT, JAVA_INT, JAVA_INT, JAVA_INT, JAVA_INT, JAVA_LONG, JAVA_INT);
	private static final MethodHandle TEX_RELEASE = fn("mc_shade_texture_release", false, null, JAVA_LONG);

	private ShadeNative() {
	}

	private static MethodHandle fn(String name, boolean critical, MemoryLayout result, MemoryLayout... args) {
		FunctionDescriptor d = result == null ? FunctionDescriptor.ofVoid(args) : FunctionDescriptor.of(result, args);
		var symbol = MetalBridge.library().find(name).orElseThrow(() -> new IllegalStateException("missing native symbol " + name));
		return critical ? LINKER.downcallHandle(symbol, d, Linker.Option.critical(false)) : LINKER.downcallHandle(symbol, d);
	}

	private static RuntimeException rethrow(Throwable t) {
		if (t instanceof RuntimeException r) return r;
		if (t instanceof Error e) throw e;
		return new IllegalStateException(t);
	}

	static long create(long ctx) { try { return (long) NEW.invokeExact(ctx); } catch (Throwable t) { throw rethrow(t); } }
	static long dummyShadow(long state) { try { return (long) DUMMY_SHADOW.invokeExact(state); } catch (Throwable t) { throw rethrow(t); } }
	static long compareSampler(long state) { try { return (long) COMPARE_SAMPLER.invokeExact(state); } catch (Throwable t) { throw rethrow(t); } }
	static void set(long frame, long offset, long shadow, long sampler) { try { SET.invokeExact(frame, offset, shadow, sampler); } catch (Throwable t) { throw rethrow(t); } }
	static void bind(long enc) { try { BIND.invokeExact(enc); } catch (Throwable t) { throw rethrow(t); } }
	static void reopenHook(boolean on) { try { REOPEN_HOOK.invokeExact(on ? 1 : 0); } catch (Throwable t) { throw rethrow(t); } }
	static int lutInit(long state, long ctx, long source, int width, int height, long err, int errCap) { try { return (int) LUT_INIT.invokeExact(state, ctx, source, width, height, err, errCap); } catch (Throwable t) { throw rethrow(t); } }
	static long lutTexture(long state) { try { return (long) LUT_TEXTURE.invokeExact(state); } catch (Throwable t) { throw rethrow(t); } }
	static void lutRender(long enc, long state) { try { LUT_RENDER.invokeExact(enc, state); } catch (Throwable t) { throw rethrow(t); } }
	static void setM2(long ctx, long look, long lookOffset, long gpu) { try { SET_M2.invokeExact(ctx, look, lookOffset, gpu); } catch (Throwable t) { throw rethrow(t); } }
	static void resource(int index, long texture) { try { RESOURCE.invokeExact(index, texture); } catch (Throwable t) { throw rethrow(t); } }
	static void resourcesAdvance(int ring) { try { RESOURCES_ADVANCE.invokeExact(ring); } catch (Throwable t) { throw rethrow(t); } }
	static long library(long ctx, long source, long err, int errCap) { try { return (long) LIBRARY.invokeExact(ctx, source, err, errCap); } catch (Throwable t) { throw rethrow(t); } }
	static long pso(long ctx, long lib, long vs, long fs, int format, int blend, long err, int errCap) { try { return (long) PSO.invokeExact(ctx, lib, vs, fs, format, blend, err, errCap); } catch (Throwable t) { throw rethrow(t); } }
	static long cpso(long ctx, long lib, long name, long err, int errCap) { try { return (long) CPSO.invokeExact(ctx, lib, name, err, errCap); } catch (Throwable t) { throw rethrow(t); } }
	static long texture(long ctx, int format, int w, int h, int lossy, long label) { try { return (long) TEXTURE.invokeExact(ctx, format, w, h, lossy, label); } catch (Throwable t) { throw rethrow(t); } }
	static long buffer(long ctx, long size) { try { return (long) BUFFER.invokeExact(ctx, size); } catch (Throwable t) { throw rethrow(t); } }
	static void pass(long enc, long pso, long target, int load, long textures, int count, long bytes, int length, long label) { try { PASS.invokeExact(enc, pso, target, load, textures, count, bytes, length, label); } catch (Throwable t) { throw rethrow(t); } }
	static long aoTexture(int w, int h, boolean table) {
		try {
			long handle = (long) AO_TEXTURE.invokeExact(ShadeBindings.ctx(), w, h, table ? 1 : 0);
			if (handle == 0) throw new IllegalStateException("AO texture allocation failed");
			return handle;
		} catch (Throwable t) {
			throw rethrow(t);
		}
	}
	static int ao(long enc, long pipeline, long target, long scene, long depth, long history, long pre, long data, long bake, long table,
			long light, long previousLight, long filter, long filtered, long params, int size) {
		try {
			return (int) AO.invokeExact(enc, pipeline, target, scene, depth, history, pre, data, bake, table,
				light, previousLight, filter, filtered, params, size);
		} catch (Throwable t) {
			throw rethrow(t);
		}
	}
	static void passPlain(long enc, long pso, long target, int load, long textures, int count, long bytes, int length, int bindGpu, long label) { try { PASS_PLAIN.invokeExact(enc, pso, target, load, textures, count, bytes, length, bindGpu, label); } catch (Throwable t) { throw rethrow(t); } }
	static void exposureRun(long enc, long histPso, long expPso, long histTex) { try { EXPOSURE_RUN.invokeExact(enc, histPso, expPso, histTex); } catch (Throwable t) { throw rethrow(t); } }
	static void dispatch(long enc, long pso, int w, int h, int tw, int th, long textures, int count, long bytes, int length, long label) { try { DISPATCH.invokeExact(enc, pso, w, h, tw, th, textures, count, bytes, length, label); } catch (Throwable t) { throw rethrow(t); } }
	static void bake(long ctx, long pso, long target) { try { BAKE.invokeExact(ctx, pso, target); } catch (Throwable t) { throw rethrow(t); } }
	static int textureWidth(long t) { try { return (int) TEX_W.invokeExact(t); } catch (Throwable t2) { throw rethrow(t2); } }
	static int textureHeight(long t) { try { return (int) TEX_H.invokeExact(t); } catch (Throwable t2) { throw rethrow(t2); } }
	static int textureFormat(long t) { try { return (int) TEX_FORMAT.invokeExact(t); } catch (Throwable t2) { throw rethrow(t2); } }
	static long textureCpu(long ctx, int w, int h, int mips, long label) { try { return (long) TEX_CPU.invokeExact(ctx, w, h, mips, label); } catch (Throwable t) { throw rethrow(t); } }
	static void textureUpload(long tex, int mip, int x, int y, int w, int h, long bytes, int rowBytes) { try { TEX_UPLOAD.invokeExact(tex, mip, x, y, w, h, bytes, rowBytes); } catch (Throwable t) { throw rethrow(t); } }
	static void textureRelease(long tex) { try { TEX_RELEASE.invokeExact(tex); } catch (Throwable t) { throw rethrow(t); } }
	static void swayFrame(long bytes) { try { SWAY_FRAME.invokeExact(bytes); } catch (Throwable t) { throw rethrow(t); } }
	static void swayClasses(long tex) { try { SWAY_CLASSES.invokeExact(tex); } catch (Throwable t) { throw rethrow(t); } }
	static long grassNew(long ctx) { try { return (long) GRASS_NEW.invokeExact(ctx); } catch (Throwable t) { throw rethrow(t); } }
	static int grassInit(long state, long ctx, long source, int format, long err, int errCap) { try { return (int) GRASS_INIT.invokeExact(state, ctx, source, format, err, errCap); } catch (Throwable t) { throw rethrow(t); } }
	static int grassDraw(long state, long enc, long color, long depth, int liveW, int liveH,
			long params, int paramsLen, long sway, int swayLen, long instances, int instBytes,
			int lod0Start, int lod0Count, int lod0Blades, int lod0Verts, int lod0Segs,
			int lod1Start, int lod1Count, int lod1Blades, int lod1Verts,
			int lod2Start, int lod2Count, int lod2Blades, int lod2Verts) {
		try {
			return (int) GRASS_DRAW.invokeExact(state, enc, color, depth, liveW, liveH,
				params, paramsLen, sway, swayLen, instances, instBytes,
				lod0Start, lod0Count, lod0Blades, lod0Verts, lod0Segs,
				lod1Start, lod1Count, lod1Blades, lod1Verts,
				lod2Start, lod2Count, lod2Blades, lod2Verts);
		} catch (Throwable t) {
			throw rethrow(t);
		}
	}
	static long plantsNew(long ctx) { try { return (long) PLANTS_NEW.invokeExact(ctx); } catch (Throwable t) { throw rethrow(t); } }
	static int plantsInit(long state, long ctx, long source, int format, long err, int errCap) { try { return (int) PLANTS_INIT.invokeExact(state, ctx, source, format, err, errCap); } catch (Throwable t) { throw rethrow(t); } }
	static int plantsAssets(long state, long ctx, long verts, int vertBytes, long texels, int texelBytes) { try { return (int) PLANTS_ASSETS.invokeExact(state, ctx, verts, vertBytes, texels, texelBytes); } catch (Throwable t) { throw rethrow(t); } }
	static int plantsDraw(long state, long enc, long color, long depth, int liveW, int liveH, long params, int paramsLen,
			long sway, int swayLen, long instances, int instBytes, long draws, int drawCount) {
		try {
			return (int) PLANTS_DRAW.invokeExact(state, enc, color, depth, liveW, liveH, params, paramsLen, sway, swayLen, instances, instBytes, draws, drawCount);
		} catch (Throwable t) {
			throw rethrow(t);
		}
	}
	static int compileSetup(long ctx, int maximize) { try { return (int) COMPILE_SETUP.invokeExact(ctx, maximize); } catch (Throwable t) { throw rethrow(t); } }
	static int compileThreadQos(int qos) { try { return (int) COMPILE_THREAD_QOS.invokeExact(qos); } catch (Throwable t) { throw rethrow(t); } }
}
