package mcopt.metal;

import com.mojang.renderpearl.api.GpuFormat;
import com.mojang.renderpearl.api.pipeline.ColorTargetState;
import com.mojang.renderpearl.api.pipeline.CompiledRenderPipeline.CreateInfo;
import com.mojang.renderpearl.api.pipeline.DepthStencilState;
import com.mojang.renderpearl.api.pipeline.PolygonMode;
import com.mojang.renderpearl.api.pipeline.RenderPassLayout;
import com.mojang.renderpearl.api.pipeline.ShaderType;
import com.mojang.renderpearl.api.pipeline.SpvModule;
import com.mojang.renderpearl.api.pipeline.UniformType;
import com.mojang.renderpearl.backend.api.BackendRenderPipeline;
import java.io.IOException;
import java.io.InputStream;
import java.io.UncheckedIOException;
import java.nio.IntBuffer;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.List;
import java.util.Map;
import java.util.Objects;
import mcopt.metal.shade.ShadeBindings;
import mcopt.metal.shade.ShadeMsl;
import mcopt.metal.shade.ShadeRender;
import mcopt.metal.shade.dh.ShadeDh;
import org.jspecify.annotations.Nullable;
import org.lwjgl.PointerBuffer;
import org.lwjgl.system.MemoryStack;
import org.lwjgl.system.MemoryUtil;
import org.lwjgl.util.spvc.Spv;
import org.lwjgl.util.spvc.SpvcMslResourceBinding;

import static org.lwjgl.util.spvc.Spvc.*;

/**
 * A pipeline is the frontend's SPIR-V run through SPIRV-Cross into Metal Shading Language, compiled by Metal.
 * Resource slots are fixed: uniform i lives in buffer/texture/sampler slot i, push constants in slot 26, vertex
 * buffers from slot 27. Vertex Y is flipped so render targets keep the same row order as OpenGL and Vulkan.
 */
final class MetalPipeline implements BackendRenderPipeline {
	// -Dmcopt.metal.gpuCount[=PATH] (measurement only, mcmetal.m): pipelines are named for the per-pipeline counts
	static final String GPU_COUNT_PATH = gpuCountPath();
	static final boolean GPU_COUNT = GPU_COUNT_PATH != null;

	private static String gpuCountPath() {
		String p = System.getProperty("mcopt.metal.gpuCount");
		return p == null || p.equals("false") ? null : p.isEmpty() || p.equals("true") ? "gpucount.jsonl" : p;
	}

	/** Metal bakes the depth attachment format into the pipeline, so like Vulkan there's one for passes with depth and one without. */
	final long withDepth;
	final long withoutDepth;
	final long depthState;
	/** The pipeline's uniforms; a uniform's index here is its binding, which is also the index the frontend binds it by (26.4). */
	final List<CreateInfo.Uniform> uniforms;
	final boolean cull;
	final boolean wireframe;
	final float depthBiasConstant;
	final float depthBiasSlope;
	final int primitive;
	final String name;
	/** MTLCompareFunction of depthState, for MetalProbe. */
	final int depthCompare;
	/** Sodium solid/cutout terrain only, with MetalTerrain on: the same pipeline fetching its own vertices; 0 otherwise. */
	final long pulled;
	private final MetalEncoder encoder;
	private boolean closed;
	/**
	 * What the pipeline was built from, kept (only when RETAIN) so variant() can build the same shaders for other attachment
	 * formats (an HDR target, a G-buffer) without the frontend: the create info, both stages' final MSL and entry points,
	 * and the pulled twin's vertex MSL (null without one). Upstream drops all of these after compiling.
	 */
	private final @Nullable CreateInfo info;
	private final @Nullable String vertexMsl, fragmentMsl, pulledMsl, vertexEntry, fragmentEntry;
	/** Whether the registry replaced the vertex / fragment stage (told to MetalShaderRegistry's format adapter). */
	final boolean registryVertex, registryFragment;
	/** DH on 26.4 can draw its composite inside Main. Keep the generated fragment for every fallback. */
	final boolean dhComposite;
	private final @Nullable Translated directFragment;
	private volatile boolean directFailed;
	/** The pipeline's declared color targets. A GI world pass can append read-only guide attachments. */
	private final int colorTargets;
	// Usually one or two variants per pipeline. Compare formats in place on a hit, snapshot them only on insertion.
	private record Variant(int[] formats, boolean depth, boolean pulled, boolean direct, long pso) {
	}

	private final List<Variant> variants = new java.util.ArrayList<>();

	private long cachedVariant(int[] formats, boolean depth, boolean pulled, boolean direct) {
		for (int i = 0; i < this.variants.size(); i++) {
			Variant v = this.variants.get(i);
			if (v.depth == depth && v.pulled == pulled && v.direct == direct && java.util.Arrays.equals(v.formats, formats)) return v.pso;
		}
		return 0;
	}

	private MetalPipeline(MetalEncoder encoder, long withDepth, long withoutDepth, long pulled, long depthState, int depthCompare, CreateInfo info,
		@Nullable Retained retained) {
		this.encoder = encoder;
		this.info = retained != null ? info : null;
		this.vertexMsl = retained != null ? retained.vertex.msl : null;
		this.fragmentMsl = retained != null ? retained.fragment.msl : null;
		this.vertexEntry = retained != null ? retained.vertex.entry : null;
		this.fragmentEntry = retained != null ? retained.fragment.entry : null;
		this.pulledMsl = retained != null ? retained.pulled : null;
		this.registryVertex = retained != null && retained.registryVertex;
		this.registryFragment = retained != null && retained.registryFragment;
		this.dhComposite = retained != null && info.name().startsWith("distanthorizons:") && ShadeDh.COMPOSITES.contains(info.name());
		this.directFragment = retained != null ? retained.directFragment : null;
		this.colorTargets = info.colorTargetStates().size();
		this.withDepth = withDepth;
		this.withoutDepth = withoutDepth;
		this.pulled = pulled;
		this.depthState = depthState;
		this.depthCompare = depthCompare;
		this.name = info.name();
		this.uniforms = info.uniforms();
		this.cull = info.cull();
		this.wireframe = info.polygonMode() == PolygonMode.WIREFRAME;
		DepthStencilState depth = info.depthStencilState();
		this.depthBiasConstant = depth != null ? depth.depthBiasConstant() : 0;
		this.depthBiasSlope = depth != null ? depth.depthBiasScaleFactor() : 0;
		this.primitive = MetalConst.primitive(info.primitiveTopology());
		// MetalDrawTap (native shading's entity shadow casters): quads with a position at 0 and a uv at location 2, sampled from "Sampler0"
		int stride = 0, uv = -1, color = -1, sampler = -1;
		boolean actorPosition = false, actorUv = false;
		if (info.primitiveTopology() == com.mojang.renderpearl.api.pipeline.PrimitiveTopology.QUADS && !info.vertexBuffers().isEmpty()) {
			stride = info.vertexBuffers().get(0).stride();
			for (CreateInfo.AttribBinding a : info.attribBindings()) {
				if (a.bufferSlot() != info.vertexBuffers().get(0).bufferSlot()) continue;
				if (a.location() == 0 && a.offset() == 0 && a.format() == GpuFormat.RGB32_FLOAT) actorPosition = true;
				if (a.location() == 2) {
					uv = a.offset();
					actorUv = a.format() == GpuFormat.RG32_FLOAT;
				}
				if (a.location() == 1 && a.format() == GpuFormat.RGBA8_UNORM) color = a.offset();
			}
			for (int i = 0; i < info.uniforms().size(); i++) if (info.uniforms().get(i).name().equals("Sampler0")) sampler = i;
		}
		this.tapActorCompatible = actorPosition && actorUv;
		this.tapStride = stride;
		this.tapColor = color;
		this.tapUv = sampler >= 0 ? uv : -1;
		this.tapSampler = sampler;
	}

	/** MetalDrawTap: vertex stride, uv offset (-1: not tappable) and the "Sampler0" uniform index of a quad pipeline. */
	final int tapStride, tapUv, tapColor, tapSampler;
	final boolean tapActorCompatible;

	/** Time spent creating pipelines so far, by step, for the bench's startup breakdown (read reflectively). */
	private static long compiled, translateNs, libraryNs, stateNs;
	/**
	 * (mcopt-shade) the format variants built so far (variant()): all of them, and those the render thread built itself on first
	 * use (each one a hitch), with their time; the slowest of those ("name [formats] ms", at most 3); and System.nanoTime() of
	 * the first pipeline compile's start and the last one's end (with the prewarm variants it builds), the window the startup
	 * reload spends compiling.
	 */
	private static long variantsBuilt, variantNs, renderVariants, renderVariantNs, firstStartNs, lastEndNs;
	private static final java.util.List<String> slowRenderVariants = new java.util.ArrayList<>();
	private static final java.util.List<Long> slowRenderVariantNs = new java.util.ArrayList<>();

	static synchronized Map<String, Object> compileStats() {
		Map<String, Object> m = new java.util.LinkedHashMap<>(Map.of("count", compiled, "translateMs", translateNs / 1e6, "libraryMs", libraryNs / 1e6, "stateMs", stateNs / 1e6, "mslCacheHits", mslHits, "mslCacheMismatches", mslMismatches));
		m.put("variants", variantsBuilt);
		m.put("variantMs", variantNs / 1e6);
		m.put("renderThreadVariants", renderVariants);
		m.put("renderThreadVariantMs", renderVariantNs / 1e6);
		m.put("slowRenderThreadVariants", String.join(", ", slowRenderVariants));
		m.put("firstStartNs", firstStartNs);
		m.put("lastEndNs", lastEndNs);
		return m;
	}

	/** (mcopt-shade) variant() built one in ns: counted, and kept among the slowest when the render thread built it. */
	private static synchronized void variantBuilt(String what, long ns) {
		variantsBuilt++;
		variantNs += ns;
		if (!"Render thread".equals(Thread.currentThread().getName())) return;
		renderVariants++;
		renderVariantNs += ns;
		int at = 0;
		while (at < slowRenderVariantNs.size() && slowRenderVariantNs.get(at) >= ns) at++;
		if (at >= 3) return;
		slowRenderVariantNs.add(at, ns);
		slowRenderVariants.add(at, what + String.format(java.util.Locale.ROOT, " %.0f ms", ns / 1e6));
		if (slowRenderVariants.size() > 3) {
			slowRenderVariants.remove(3);
			slowRenderVariantNs.remove(3);
		}
	}

	static @Nullable MetalPipeline compile(MetalEncoder encoder, CreateInfo info) {
		if (MetalShaderRegistry.get(info.name()) == null) return compile(encoder, info, false);
		try {
			MetalPipeline built;
			try {
				built = compile(encoder, info, true);
			} catch (RuntimeException e) {
				// (mcopt-shade) With shaders compiling several at once (ShadeCompile's pool), a compile that crashes Metal's compiler
				// service fails the requests in flight with it (XPC_ERROR_CONNECTION_INTERRUPTED): such a failure is tried once more
				if (MetalShaderRegistry.prewarmRunner() == null || !String.valueOf(e.getMessage()).contains("XPC_ERROR_CONNECTION_INTERRUPTED")) throw e;
				built = compile(encoder, info, true);
			}
			mcopt.metal.shade.ShadeRobust.registryBuilt(info.name(), true); // mcopt-shade M3.3 (no-op unless it failed before)
			return built;
		} catch (RuntimeException e) {
			// A registry (native shading) variant that doesn't build, e.g. against a resource pack's own core shader: the
			// game's shaders instead of a crash.
			System.out.println("mcopt-metal: registry MSL for " + info.name() + " failed to build, using the game's shaders: " + String.valueOf(e.getMessage()).lines().findFirst().orElse(""));
			mcopt.metal.shade.ShadeRobust.registryBuilt(info.name(), false); // mcopt-shade M3.3: what depends on it steps back too
			return compile(encoder, info, false);
		}
	}

	private static @Nullable MetalPipeline compile(MetalEncoder encoder, CreateInfo info, boolean useRegistry) {
		long ctx = encoder.ctx;
		long t0 = System.nanoTime(), t1 = t0, t2 = t0;
		SpvModule vertex = shader(info, ShaderType.VERTEX), fragment = shader(info, ShaderType.FRAGMENT);
		long vlib = 0, flib = 0, plib = 0;
		try (MemoryStack stack = MemoryStack.stackPush()) {
			long err = stack.nmalloc(1, 4096);
			Translated v = translate(vertex, info.uniforms().size(), info.primitiveTopology() == com.mojang.renderpearl.api.pipeline.PrimitiveTopology.POINTS);
			Translated f = translate(fragment, info.uniforms().size(), false);
			if (DUMP_DIR != null) dump(info.name(), v, f);
			MetalShaderRegistry.Variant registered = useRegistry ? registered(info) : null;
			Translated composite = null;
			if (registered != null) {
				// mcopt-shade M3.3: dev-only injected failure (-Dmcopt.shade.dev.failCompile), tests the fallback below; inert unset
				if (mcopt.metal.shade.ShadeRobust.failCompile(info.name())) throw new IllegalStateException(info.name() + ": injected shader build failure (-Dmcopt.shade.dev.failCompile)");
				v = apply(registered.vertex(), registered.vertexEntry(), v, info);
				Translated replacement = apply(registered.fragment(), registered.fragmentEntry(), f, info);
				if (ShadeDh.COMPOSITES.contains(info.name())) composite = replacement;
				else f = replacement;
			}
			if (OVERRIDE_DIR != null) {
				v = override(info.name() + ".vs.metal", v);
				f = override(info.name() + ".fs.metal", f);
			}
			if (UNCACHED) {
				v = new Translated("// " + UNCACHED_NONCE + "\n" + v.msl, v.entry);
				f = new Translated("// " + UNCACHED_NONCE + "\n" + f.msl, f.entry);
			}
			t1 = System.nanoTime();
			vlib = libraryNew(ctx, stack, v.msl, err);
			if (vlib == 0) throw new IllegalStateException(info.name() + " vertex: " + MemoryUtil.memUTF8(err) + "\n" + v.msl);
			flib = libraryNew(ctx, stack, f.msl, err);
			if (flib == 0) throw new IllegalStateException(info.name() + " fragment: " + MemoryUtil.memUTF8(err) + "\n" + f.msl);
			t2 = System.nanoTime();
			long vname = MemoryUtil.memAddress(stack.UTF8(v.entry)), fname = MemoryUtil.memAddress(stack.UTF8(f.entry));
			DepthStencilState depth = info.depthStencilState();
			boolean subpassHasDepth = info.subpass().depthStencilAttachment() != RenderPassLayout.ATTACHMENT_UNUSED;
			if (GPU_COUNT) Native.gpuCountLabel(info.name());  // -Dmcopt.metal.gpuCount: names the per-pipeline counts
			long withDepth = pipelineNewCounted(ctx, vlib, vname, flib, fname, describe(stack, info, true, true), err, 4096);
			if (withDepth == 0) throw new IllegalStateException(info.name() + ": " + MemoryUtil.memUTF8(err));
			long withoutDepth = 0;
			// (26.4) A pipeline can carry a DepthStencilState (e.g. WATER_MASK: DepthStencilState.DEFAULT) even when its
			// subpass has no depth attachment (RenderPassLayouts.WATER_MASK); build withoutDepth for depthless subpasses too.
			if (depth == null || !subpassHasDepth) {
				if (GPU_COUNT) Native.gpuCountLabel(info.name() + " (no depth)");
				withoutDepth = pipelineNewCounted(ctx, vlib, vname, flib, fname, describe(stack, info, false, true), err, 4096);
				if (withoutDepth == 0) throw new IllegalStateException(info.name() + ": " + MemoryUtil.memUTF8(err));
			}
			long pulled = 0;
			int compare = depth == null ? 7 : MetalConst.compare(depth.depthTest());
			long depthState = Native.depthStateNew(ctx, compare, depth != null && depth.writeDepth() ? 1 : 0);
			MetalPipeline pipeline = new MetalPipeline(encoder, withDepth, withoutDepth, pulled, depthState, compare, info,
				RETAIN ? new Retained(v, f, null, registered != null && registered.vertex() != null, registered != null && registered.fragment() != null && composite == null, composite) : null);
			pipeline.prewarm();
			return pipeline;
		} finally {
			if (vlib != 0) Native.release(vlib);
			if (flib != 0) Native.release(flib);
			if (plib != 0) Native.release(plib);
			long t3 = System.nanoTime();
			synchronized (MetalPipeline.class) {
				compiled++;
				translateNs += t1 - t0;
				libraryNs += t2 - t1;
				stateNs += t3 - t2;
				if (firstStartNs == 0 || t0 < firstStartNs) firstStartNs = t0;
				if (t3 > lastEndNs) lastEndNs = t3;
			}
		}
	}

	/** -Dmcopt.metal.dumpMsl=DIR writes every pipeline's generated Metal source there, for reading what the GPU actually runs. */
	private static final @Nullable String DUMP_DIR = System.getProperty("mcopt.metal.dumpMsl");
	/** -Dmcopt.metal.overrideMsl=DIR uses DIR/NAME.{vs,fs}.metal instead of the generated source when present: shader experiments without a rebuild. */
	private static final @Nullable String OVERRIDE_DIR = System.getProperty("mcopt.metal.overrideMsl");

	/**
	 * Keep each pipeline's create info and final MSL for variant(): on with the native shading pipeline (-Dmcopt.shade=true)
	 * or -Dmcopt.metal.retainMsl=true; off, pipelines are exactly upstream's.
	 */
	static final boolean RETAIN = Boolean.getBoolean("mcopt.shade") || Boolean.getBoolean("mcopt.metal.retainMsl");

	/**
	 * mc_library_new on msl. Sources over 16 KB go through a malloc'd copy instead of the thread's MemoryStack (64 KB by
	 * default): native shading prepends ~25 KB of shared MSL, and a pipeline's stages are encoded on the same stack.
	 */
	private static long libraryNew(long ctx, MemoryStack stack, String msl, long err) {
		if (msl.length() < 16384) return Native.libraryNew(ctx, MemoryUtil.memAddress(stack.UTF8(msl)), err, 4096);
		java.nio.ByteBuffer source = MemoryUtil.memUTF8(msl);
		try {
			return Native.libraryNew(ctx, MemoryUtil.memAddress(source), err, 4096);
		} finally {
			MemoryUtil.memFree(source);
		}
	}

	private record Retained(Translated vertex, Translated fragment, @Nullable String pulled, boolean registryVertex, boolean registryFragment,
		@Nullable Translated directFragment) {
	}

	/** Pipelines whose registry variant was skipped (incompatible inputs), logged once each. */
	private static final java.util.Set<String> SKIPPED = java.util.concurrent.ConcurrentHashMap.newKeySet();

	private static MetalShaderRegistry.@Nullable Variant registered(CreateInfo info) {
		MetalShaderRegistry.Variant variant = MetalShaderRegistry.get(info.name());
		if (variant == null) return null;
		if (info.name().startsWith("distanthorizons:") && ShadeDh.PIPELINES.contains(info.name()) && !dhTerrainLayout(info, ShadeDh.FORMAT)) {
			if (SKIPPED.add(info.name())) System.out.println("mcopt-metal: registry MSL for " + info.name()
				+ " skipped, unexpected vertex layout for " + ShadeDh.FORMAT + ": " + info.vertexBuffers() + " " + info.attribBindings() + " " + info.uniforms());
			return null;
		}
		for (String required : variant.required()) {
			if (info.uniforms().stream().noneMatch(u -> u.name().equals(required))) {
				if (SKIPPED.add(info.name())) System.out.println("mcopt-metal: registry MSL for " + info.name() + " skipped, the pipeline has no uniform " + required);
				return null;
			}
		}
		return variant;
	}

	/** DH reuses its pipeline names across incompatible layouts. Check the complete descriptor before creating a Metal PSO. */
	private static boolean dhTerrainLayout(CreateInfo info, DhCompat.Format format) {
		if (format == DhCompat.Format.RECORD_35) { // no vertex input: the stage reads the faces from a texture and a texel buffer
			return info.vertexBuffers().isEmpty() && info.attribBindings().isEmpty()
				&& info.uniforms().stream().anyMatch(u -> u.name().equals("uQuadRecords") && u.type() == UniformType.COMBINED_IMAGE_SAMPLER)
				&& info.uniforms().stream().anyMatch(u -> u.name().equals("uModelQuadTable") && u.type() == UniformType.TEXEL_BUFFER
					&& u.gpuFormat() == GpuFormat.RGBA32_UINT);
		}
		if (info.vertexBuffers().size() != 1) return false;
		CreateInfo.VertexBuffer vb = info.vertexBuffers().getFirst();
		if (vb.bufferSlot() != 0 || vb.stepRate() != 0) return false;
		return switch (format) {
			case LEGACY_33 -> vb.stride() == 16 && List.of(
				new CreateInfo.AttribBinding(0, 0, 0, GpuFormat.RGB16_UINT),
				new CreateInfo.AttribBinding(0, 1, 6, GpuFormat.R16_UINT),
				new CreateInfo.AttribBinding(0, 2, 8, GpuFormat.RGBA8_UNORM),
				new CreateInfo.AttribBinding(0, 3, 12, GpuFormat.R8_UINT),
				new CreateInfo.AttribBinding(0, 4, 13, GpuFormat.R8_UINT),
				new CreateInfo.AttribBinding(0, 5, 14, GpuFormat.R16_UINT)).equals(info.attribBindings());
			case MODEL_34 -> vb.stride() == 24 && List.of(
				new CreateInfo.AttribBinding(0, 0, 0, GpuFormat.RGBA16_UINT),
				new CreateInfo.AttribBinding(0, 1, 8, GpuFormat.RGBA8_UNORM),
				new CreateInfo.AttribBinding(0, 2, 12, GpuFormat.RGBA8_UINT),
				new CreateInfo.AttribBinding(0, 3, 16, GpuFormat.RGBA8_UINT),
				new CreateInfo.AttribBinding(0, 4, 20, GpuFormat.RGBA8_UINT)).equals(info.attribBindings());
			case RECORD_35, UNKNOWN -> false;
		};
	}

	private static Translated apply(java.util.function.@Nullable UnaryOperator<String> stage, String entry, Translated current, CreateInfo info) {
		if (stage == null) return current;
		List<String> names = info.uniforms().stream().map(CreateInfo.Uniform::name).toList();
		return new Translated(MetalShaderRegistry.slotDefines(names) + stage.apply(current.msl), entry);
	}

	/**
	 * -Dmcopt.metal.uncachedMsl=true gives every source a per-launch prefix so Metal's on-disk shader cache misses: what the
	 * first launch after install or a macOS update pays (about +0.7 s of boot on the M4 mini).
	 */
	private static final boolean UNCACHED = Boolean.getBoolean("mcopt.metal.uncachedMsl");
	private static final long UNCACHED_NONCE = System.nanoTime();

	/** -Dmcopt.metal.builtinMsl=false compiles Sodium's terrain from its own SPIR-V again, for A/B runs. */
	private static final boolean BUILTIN_MSL = Boolean.parseBoolean(System.getProperty("mcopt.metal.builtinMsl", "true"));
	/**
	 * Pipelines that use the hand-written MSL in resources/mcopt/metal/msl, with the ALPHA_CUTOUT define Sodium's
	 * ShaderChunkRenderer gives each. Only these exact names: Sodium's OIT variants are named differently and keep their SPIR-V.
	 */
	private static final Map<String, String> SODIUM_TERRAIN = Map.of(
		"sodium:pipeline/solid_terrain", "",
		"sodium:pipeline/cutout_terrain", "#define ALPHA_CUTOUT 0.5\n",
		"sodium:pipeline/translucent_terrain", "#define ALPHA_CUTOUT 0.01\n");

	private static String resource(String name) {
		try (InputStream in = MetalPipeline.class.getResourceAsStream("/mcopt/metal/msl/" + name)) {
			return new String(Objects.requireNonNull(in, name).readAllBytes(), StandardCharsets.UTF_8);
		} catch (IOException e) {
			throw new UncheckedIOException(e);
		}
	}

	private static String fileName(String pipelineName) {
		return pipelineName.replaceAll("[^A-Za-z0-9._-]", "_");
	}

	/** dump(): the sources already written per pipeline name (several pipelines can share one). */
	private static final Map<String, java.util.List<Integer>> DUMPED = new java.util.HashMap<>();

	/**
	 * Writes NAME.{vs,fs}.metal; another pipeline with the same name but different sources (MC 26.3 registers three
	 * "item_cutout": plain, glint, glint special) gets NAME~1, NAME~2... (a reload's identical sources write nothing new).
	 */
	private static synchronized void dump(String name, Translated v, Translated f) {
		java.util.List<Integer> seen = DUMPED.computeIfAbsent(name, k -> new java.util.ArrayList<>());
		int hash = (v.msl + "\u0000" + f.msl).hashCode(), k = seen.indexOf(hash);
		if (k < 0) {
			seen.add(hash);
			k = seen.size() - 1;
		}
		String file = fileName(name) + (k == 0 ? "" : "~" + k);
		try {
			Files.createDirectories(Path.of(DUMP_DIR));
			Files.writeString(Path.of(DUMP_DIR, file + ".vs.metal"), v.msl);
			Files.writeString(Path.of(DUMP_DIR, file + ".fs.metal"), f.msl);
		} catch (IOException e) {
			throw new UncheckedIOException(e);
		}
	}

	private static Translated override(String name, Translated generated) {
		Path file = Path.of(OVERRIDE_DIR, fileName(name));
		if (!Files.exists(file)) return generated;
		try {
			System.out.println("mcopt-metal: using " + file);
			return new Translated(Files.readString(file), generated.entry);
		} catch (IOException e) {
			throw new UncheckedIOException(e);
		}
	}

	private static SpvModule shader(CreateInfo info, ShaderType type) {
		return info.shaders().stream().filter(s -> s.type() == type).findFirst()
			.orElseThrow(() -> new IllegalStateException(info.name() + " has no " + type + " shader"));
	}

	/** Packs the pipeline layout into the int array mc_pipeline_new reads (see mcmetal.m); no vertex input for shaders that pull their own. */
	private static long describe(MemoryStack stack, CreateInfo info, boolean hasDepth, boolean vertexInput) {
		return describe(stack, info, hasDepth, vertexInput, null, false, false, false);
	}

	/** colorFormats: the redirected targets (with optional GI guides, DH view depth or particle mask), or null to keep the pipeline's own. */
	private static long describe(MemoryStack stack, CreateInfo info, boolean hasDepth, boolean vertexInput, int @Nullable [] colorFormats, boolean writeExtra,
		boolean writeParticles, boolean programmableBlend) {
		int targetCount = colorFormats != null ? colorFormats.length : info.colorTargetStates().size();
		IntBuffer d = stack.mallocInt(5 + info.vertexBuffers().size() * 3 + info.attribBindings().size() * 4 + targetCount * 9);
		List<CreateInfo.VertexBuffer> buffers = vertexInput ? info.vertexBuffers() : List.of();
		List<CreateInfo.AttribBinding> attributes = vertexInput ? info.attribBindings() : List.of();
		d.put(buffers.size());
		for (CreateInfo.VertexBuffer vb : buffers) d.put(MetalConst.VERTEX_BUFFER_BASE + vb.bufferSlot()).put(vb.stride()).put(vb.stepRate());
		d.put(attributes.size());
		for (CreateInfo.AttribBinding a : attributes) {
			d.put(a.location()).put(MetalConst.VERTEX_BUFFER_BASE + a.bufferSlot()).put(a.offset()).put(MetalConst.vertexFormat(a.format()));
		}
		d.put(targetCount);
		int target = 0;
		for (@Nullable ColorTargetState c : info.colorTargetStates()) {
			int index = target++;
			if (c == null) {
				d.put(new int[9]);
				continue;
			}
			// MTLColorWriteMask is ABGR-ordered (red = 8), renderpearl's is RGBA-ordered (red = 1).
			int mask = (c.writeRed() ? 8 : 0) | (c.writeGreen() ? 4 : 0) | (c.writeBlue() ? 2 : 0) | (c.writeAlpha() ? 1 : 0);
			// Only the direct DH fragment owns HDR alpha (TAAU distance), even for an RGB-only game target.
			boolean fetch = programmableBlend && index == 0;
			// (mcopt.shade) The RGBA16F scene's alpha holds a waving plant's step (terrain_own.metal, taa.metal taaPlantStep). A rain
			// streak blended over it, alpha 0.1, turned a resting blade's 1336 into 1202, a step of 7 x 10 px: rain and snow leave it.
			if (!fetch && ShadeBindings.ON && index == 0 && colorFormats != null && colorFormats[0] == ShadeRender.RGBA16F && ShadeMsl.WEATHER.equals(info.name())) mask &= ~1;
			d.put(colorFormats != null ? colorFormats[index] : colorPixelFormat(info, index)).put(fetch ? mask | 1 : mask);
			if (!fetch && c.blendFunction().isPresent()) {
				var b = c.blendFunction().get();
				d.put(1).put(MetalConst.blendFactor(b.color().sourceFactor())).put(MetalConst.blendFactor(b.color().destFactor())).put(MetalConst.blendOp(b.color().op()))
					.put(MetalConst.blendFactor(b.alpha().sourceFactor())).put(MetalConst.blendFactor(b.alpha().destFactor())).put(MetalConst.blendOp(b.alpha().op()));
			} else {
				d.put(new int[] {0, 1, 0, 0, 1, 0, 0});
			}
		}
		// World pipelines (sky, particles, entities) share the render pass with terrain. Metal requires
		// their PSOs to describe every attachment, even where these fragment shaders write nothing.
		while (target < targetCount) {
			int format = colorFormats[target++];
			if (format == ShadeRender.R8 && writeParticles) {
				// Red only, MTLBlendOperationMax: a faint particle over a solid one cannot erase its coverage.
				d.put(format).put(8).put(new int[] {1, 1, 1, 4, 1, 1, 4});
			} else {
				d.put(format).put(writeExtra && format != ShadeRender.R8 ? 15 : 0);
				d.put(new int[] {0, 1, 0, 0, 1, 0, 0});
			}
		}
		d.put(hasDepth ? MetalConst.pixelFormat(depthFormat(info)) : 0);
		d.put(MetalConst.topologyClass(info.primitiveTopology()));
		return MemoryUtil.memAddress(d.flip());
	}

	/**
	 * (26.4) The format of color target i: a pipeline is built for a subpass of a render pass layout, whose attachments carry the
	 * formats (ColorTargetState no longer has one). A target the subpass leaves unused (-1) gets the main target's RGBA8.
	 */
	static int colorPixelFormat(CreateInfo info, int target) {
		RenderPassLayout.Subpass subpass = info.subpass();
		int attachment = target < subpass.colorAttachments().size() ? subpass.colorAttachments().getByte(target) : RenderPassLayout.ATTACHMENT_UNUSED;
		if (attachment == RenderPassLayout.ATTACHMENT_UNUSED) return MetalConst.pixelFormat(GpuFormat.RGBA8_UNORM);
		return MetalConst.pixelFormat(subpass.renderPassLayout().attachmentFormats().get(attachment));
	}

	/** (26.4) The subpass's depth attachment format, Depth32Float when it has none (the pass-without-depth PSO doesn't use it). */
	static GpuFormat depthFormat(CreateInfo info) {
		RenderPassLayout.Subpass subpass = info.subpass();
		int attachment = subpass.depthStencilAttachment();
		if (attachment == RenderPassLayout.ATTACHMENT_UNUSED) return GpuFormat.D32_FLOAT;
		GpuFormat format = subpass.renderPassLayout().attachmentFormats().get(attachment);
		return format.hasDepthAspect() ? format : GpuFormat.D32_FLOAT;
	}

	private record Translated(String msl, String entry) {
	}

	/**
	 * -Dmcopt.startup.mslCache=true: SPIRV-Cross's output for a module is a pure function of its SPIR-V, stage, uniform count and point-size topology
	 * (and of this mod's and SPIRV-Cross's versions), so it is kept on disk under <game dir>/mcopt-cache/msl/ and read back on the
	 * next launch instead of translated again (the translation is ~0.15-0.3 s of every startup on the main thread).
	 */
	private static final String MSL_MODE = System.getProperty("mcopt.startup.mslCache", "false");
	/** true: use the cache; verify: use it and also translate every hit, counting any difference (mslCacheMismatches). */
	private static final boolean MSL_CACHE = MSL_MODE.equals("true") || MSL_MODE.equals("verify");
	static int mslMismatches;
	private static final java.nio.file.Path MSL_DIR = MSL_CACHE ? (System.getProperty("mcopt.startup.mslCacheDir") != null
		? java.nio.file.Path.of(System.getProperty("mcopt.startup.mslCacheDir"))
		: net.fabricmc.loader.api.FabricLoader.getInstance().getGameDir().resolve("mcopt-cache").resolve("msl")) : null;
	/** What the translation depends on besides its inputs: this class's code (options, bindings) and the SPIRV-Cross build. */
	private static final String MSL_KEY_SALT = MSL_CACHE ? mslSalt() : null;

	private static String mslSalt() {
		try (java.io.InputStream in = MetalPipeline.class.getResourceAsStream("MetalPipeline.class")) {
			byte[] code = in.readAllBytes();
			return "mcopt-msl-1|" + java.util.HexFormat.of().formatHex(java.security.MessageDigest.getInstance("SHA-256").digest(code))
				+ "|" + org.lwjgl.Version.getVersion();
		} catch (Exception e) {
			throw new IllegalStateException("mslCache salt", e);
		}
	}
	static int mslHits, mslMisses;

	private static Translated translate(SpvModule module, int uniformCount, boolean pointSize) {
		if (!MSL_CACHE) return translateNow(module, uniformCount, pointSize);
		String key;
		try {
			java.security.MessageDigest md = java.security.MessageDigest.getInstance("SHA-256");
			md.update(MSL_KEY_SALT.getBytes(java.nio.charset.StandardCharsets.UTF_8));
			md.update((byte) module.type().ordinal());
			md.update((byte) (pointSize ? 1 : 0));
			md.update(java.nio.ByteBuffer.allocate(4).putInt(uniformCount).array());
			md.update(module.spv().duplicate());
			key = java.util.HexFormat.of().formatHex(md.digest());
		} catch (java.security.NoSuchAlgorithmException e) {
			return translateNow(module, uniformCount, pointSize);
		}
		java.nio.file.Path file = MSL_DIR.resolve(key);
		try {
			String text = java.nio.file.Files.readString(file);
			int nl = text.indexOf('\n');
			if (nl > 0) {
				mslHits++;
				Translated hit = new Translated(text.substring(nl + 1), text.substring(0, nl));
				if (MSL_MODE.equals("verify") && !hit.equals(translateNow(module, uniformCount, pointSize))) mslMismatches++;
				return hit;
			}
		} catch (java.io.IOException missing) {
			// not cached yet
		}
		Translated t = translateNow(module, uniformCount, pointSize);
		mslMisses++;
		try {
			java.nio.file.Files.createDirectories(MSL_DIR);
			java.nio.file.Path tmp = java.nio.file.Files.createTempFile(MSL_DIR, key, ".tmp");
			java.nio.file.Files.writeString(tmp, t.entry + "\n" + t.msl);
			java.nio.file.Files.move(tmp, file, java.nio.file.StandardCopyOption.ATOMIC_MOVE, java.nio.file.StandardCopyOption.REPLACE_EXISTING);
		} catch (java.io.IOException e) {
			// a cache that can't be written is just a slower launch
		}
		return t;
	}

	private static Translated translateNow(SpvModule module, int uniformCount, boolean pointSize) {
		boolean vertex = module.type() == ShaderType.VERTEX;
		int model = vertex ? Spv.SpvExecutionModelVertex : Spv.SpvExecutionModelFragment;
		IntBuffer spirv = module.spv().asIntBuffer();
		try (MemoryStack stack = MemoryStack.stackPush()) {
			PointerBuffer out = stack.callocPointer(1);
			check(0, spvc_context_create(out), "context");
			long context = out.get(0);
			try {
				check(context, spvc_context_parse_spirv(context, spirv, spirv.remaining(), out), "parse");
				long ir = out.get(0);
				check(context, spvc_context_create_compiler(context, SPVC_BACKEND_MSL, ir, SPVC_CAPTURE_MODE_TAKE_OWNERSHIP, out), "compiler");
				long compiler = out.get(0);
				check(context, spvc_compiler_create_compiler_options(compiler, out), "options");
				long options = out.get(0);
				spvc_compiler_options_set_uint(options, SPVC_COMPILER_OPTION_MSL_VERSION, 30000);
				spvc_compiler_options_set_uint(options, SPVC_COMPILER_OPTION_MSL_PLATFORM, SPVC_MSL_PLATFORM_MACOS);
				spvc_compiler_options_set_bool(options, SPVC_COMPILER_OPTION_MSL_TEXTURE_BUFFER_NATIVE, true);
				if (vertex) {
					spvc_compiler_options_set_bool(options, SPVC_COMPILER_OPTION_FLIP_VERTEX_Y, true);
					// OpenGL ignores gl_PointSize for lines/triangles. Metal rejects that output on
					// non-point pipelines (e.g. MaLiLib outlines); preserve it only for actual points.
					spvc_compiler_options_set_bool(options, SPVC_COMPILER_OPTION_MSL_ENABLE_POINT_SIZE_BUILTIN, pointSize);
				}
				check(context, spvc_compiler_install_compiler_options(compiler, options), "install options");
				for (int i = 0; i < uniformCount; i++) bind(stack, compiler, model, 0, i, i);
				bind(stack, compiler, model, SPVC_MSL_PUSH_CONSTANT_DESC_SET, SPVC_MSL_PUSH_CONSTANT_BINDING, MetalConst.PUSH_CONSTANTS_INDEX);
				check(context, spvc_compiler_compile(compiler, out), "compile");
				String msl = MemoryUtil.memUTF8(out.get(0));
				return new Translated(msl, spvc_compiler_get_cleansed_entry_point_name(compiler, "main", model));
			} finally {
				spvc_context_destroy(context);
			}
		}
	}

	private static void bind(MemoryStack stack, long compiler, int model, int set, int binding, int slot) {
		SpvcMslResourceBinding b = SpvcMslResourceBinding.calloc(stack);
		spvc_msl_resource_binding_init(b);
		b.stage(model).desc_set(set).binding(binding).msl_buffer(slot).msl_texture(slot).msl_sampler(slot);
		spvc_compiler_msl_add_resource_binding(compiler, b);
	}

	private static void check(long context, int result, String step) {
		if (result != 0) {
			throw new IllegalStateException("SPIRV-Cross " + step + " failed: " + (context != 0 ? spvc_context_get_last_error_string(context) : result));
		}
	}

	/**
	 * This pipeline's shaders and state for other color attachment formats: colorFormats holds an MTLPixelFormat per color
	 * target (same count as the pipeline's), depth whether the pass has a (Depth32Float) depth attachment, pulled the
	 * MetalTerrain twin (0 when there is none). Built on first use from the retained MSL (Metal's shader cache makes the
	 * recompile cheap) and cached until the pipeline closes. Needs RETAIN (-Dmcopt.shade=true or -Dmcopt.metal.retainMsl=true).
	 */
	long variant(int[] colorFormats, boolean depth, boolean pulled) {
		return this.variant(colorFormats, depth, pulled, this.directFragment != null && ShadeDh.directFrame());
	}

	private long variant(int[] colorFormats, boolean depth, boolean pulled, boolean allowDirect) {
		return this.variant(colorFormats, depth, pulled, allowDirect, false);
	}

	private long variant(int[] colorFormats, boolean depth, boolean pulled, boolean allowDirect, boolean plain) {
		if (this.info == null) throw new IllegalStateException("MetalPipeline.variant needs -Dmcopt.shade=true or -Dmcopt.metal.retainMsl=true");
		if (!acceptsFormats(colorFormats)) {
			throw new IllegalArgumentException(this.name + " has " + this.info.colorTargetStates().size() + " color targets, not " + colorFormats.length);
		}
		if (pulled && this.pulledMsl == null) return 0;
		MetalShaderRegistry.FormatAdapter canon = MetalShaderRegistry.formatAdapter();
		if (canon != null) colorFormats = canon.canonical(this.name, colorFormats);
		boolean direct = allowDirect && depth && this.directFragment != null && !this.directFailed && colorFormats[0] == ShadeRender.RGBA16F;
		synchronized (this) {
			if (this.closed) throw new IllegalStateException(this.name + " is closed");
			long cached = this.cachedVariant(colorFormats, depth, pulled, direct);
			if (cached != 0) return cached;
		}
		String key = java.util.Arrays.toString(colorFormats) + (depth ? "+d" : "") + (pulled ? "+p" : "") + (direct ? "+dh" : "");
		// (mcopt-shade) built outside the lock, so the prewarm can build several of a pipeline's variants at once
		// (MetalShaderRegistry.PrewarmRunner); a key two threads built at the same time keeps the first one stored
		long t0 = System.nanoTime(), ctx = this.encoder.ctx, vlib = 0, flib = 0, pso;
		try (MemoryStack stack = MemoryStack.stackPush()) {
			long err = stack.nmalloc(1, 4096);
			String vsrc = pulled ? this.pulledMsl : this.vertexMsl, fsrc = this.fragmentMsl;
			if (direct) {
				// Keep DH's original far-plane vertex stage and depth state. The fragment already converts to HDR.
				fsrc = this.directFragment.msl;
			} else if (plain) {
				fsrc = canon.plainFragment(fsrc, colorFormats);
			} else if (canon != null) {
				vsrc = canon.vertex(this.name, vsrc, this.registryVertex || pulled, colorFormats);
				fsrc = canon.fragment(this.name, fsrc, this.registryFragment, colorFormats);
			}
			vlib = libraryNew(ctx, stack, vsrc, err);
			if (vlib == 0) throw new IllegalStateException(this.name + " variant vertex: " + MemoryUtil.memUTF8(err));
			flib = libraryNew(ctx, stack, fsrc, err);
			if (flib == 0) throw new IllegalStateException(this.name + " variant fragment: " + MemoryUtil.memUTF8(err));
			long vname = MemoryUtil.memAddress(stack.UTF8(this.vertexEntry)), fname = MemoryUtil.memAddress(stack.UTF8(direct ? this.directFragment.entry : this.fragmentEntry));
			boolean writeExtra = colorFormats.length == 2 && ShadeDh.writesAo(this.name, this.registryFragment, colorFormats);
			if (mcopt.metal.shade.ShadeExperimental.PTGI && mcopt.metal.shade.ShadeEntity.writesGiGuides(fsrc)) {
				var primary = this.info.colorTargetStates().getFirst();
				var depthState = this.info.depthStencilState();
				writeExtra = depth && depthState != null && primary != null
					&& (depthState.writeDepth() && primary.blendFunction().isEmpty() || mcopt.metal.shade.ShadeEntity.blendsGiGuides(fsrc));
			}
			boolean writeParticles = !direct && ShadeBindings.ON && ShadeMsl.particleFormats(colorFormats) && ShadeMsl.writesParticleMask(fsrc);
			pso = pipelineNewCounted(ctx, vlib, vname, flib, fname, describe(stack, this.info, depth, !pulled,
				MetalHooks.pixelFormats(colorFormats), writeExtra, writeParticles, direct), err, 4096);
			if (pso == 0) throw new IllegalStateException(this.name + " variant " + key + ": " + MemoryUtil.memUTF8(err));
		} finally {
			if (vlib != 0) Native.release(vlib);
			if (flib != 0) Native.release(flib);
		}
		variantBuilt(this.name + " " + key, System.nanoTime() - t0);
		synchronized (this) {
			long stored = this.cachedVariant(colorFormats, depth, pulled, direct);
			if (this.closed || stored != 0) Native.release(pso); // never handed out: nothing in flight uses it
			if (this.closed) throw new IllegalStateException(this.name + " is closed");
			if (stored != 0) return stored;
			this.variants.add(new Variant(colorFormats.clone(), depth, pulled, direct, pso));
			return pso;
		}
	}

	/**
	 * The PSO to draw with in a pass whose color attachments have formats (null: this pipeline's own), with or without
	 * depth. Zero for a DH redirect tells the pass to drop R32F before binding the original PSO.
	 */
	long state(int @Nullable [] formats, boolean depth) {
		return this.state(formats, depth, this.directFragment != null && ShadeDh.directFrame());
	}

	private long state(int @Nullable [] formats, boolean depth, boolean allowDirect) {
		long own = depth ? this.withDepth : this.withoutDepth;
		if (this.registryFragment && ShadeDh.WATER.equals(this.name) && mcopt.metal.shade.water.ShadeWater.starReflCode() != 0) {
			// (built the first time the far sea is drawn, day or night, so that it is there when the stars come out)
			long stars = this.background(formats, depth, ShadeDh.STARS);
			if (stars != 0 && mcopt.metal.shade.water.ShadeWater.starsNow()) return stars;
		}
		if (formats == null) return own;
		boolean dh = formats.length == 2 && ShadeDh.aoTarget(formats);
		if (this.info == null || !acceptsFormats(formats)) {
			if (!dh) return own;
			ShadeDh.disableAo();
			return 0;
		}
		if (dh && ShadeDh.OPAQUE.equals(this.name) && !this.registryFragment) ShadeDh.disableAo();
		// Count a possible writer on bind, including cache hits. variant() also runs on prewarm workers.
		if (ShadeBindings.ON && ShadeMsl.particleFormats(formats) && ShadeMsl.particlePipeline(this.name))
			mcopt.metal.shade.ShadePost.particlePipelineBound();
		try {
			return this.variant(formats, depth, false, allowDirect);
		} catch (RuntimeException e) {
			if (allowDirect && depth && this.directFragment != null && !this.directFailed) {
				this.directFailed = true;
				System.out.println("mcopt-metal: direct " + this.name + " failed, trying generated HDR: " + firstLine(e));
				return this.state(formats, depth, false);
			}
			if (FAILED_VARIANTS.add(this.name)) System.out.println("mcopt-metal: no " + java.util.Arrays.toString(formats) + " variant of " + this.name + ": " + firstLine(e));
			if (dh) {
				boolean retry = ShadeDh.writesAo(this.name, this.registryFragment, formats);
				ShadeDh.disableAo();
				if (retry) {
					// Retry the ordinary opaque fragment with the second write mask off.
					try {
						return this.variant(formats, depth, false);
					} catch (RuntimeException ignored) {
						// Reopen on the original attachments below.
					}
				}
				return 0;
			}
			if (!this.canBePlain(formats, e)) return own;
			try {
				return this.variant(formats, depth, false, false, true);
			} catch (RuntimeException again) {
				if (FAILED_VARIANTS.add(this.name + "+plain")) System.out.println("mcopt-metal: no plain variant of " + this.name + ": " + firstLine(again));
				return own;
			}
		}
	}

	/**
	 * Whether the adapter's rewritten stages failed on their source (a resource pack's shader of another shape), so that the
	 * pipeline's own stages are worth building with only the colour converted: its own state writes display-referred colours
	 * at another format. Not after a crash of Metal's compiler service: the next try builds the real variant.
	 */
	private boolean canBePlain(int[] formats, RuntimeException e) {
		MetalShaderRegistry.FormatAdapter adapter = MetalShaderRegistry.formatAdapter();
		return adapter != null && !this.registryVertex && !this.registryFragment && sourceError(e) && adapter.plainFragment(this.fragmentMsl, formats) != null;
	}

	private static boolean sourceError(RuntimeException e) {
		return String.valueOf(e.getMessage()).lines().anyMatch(l -> l.contains("program_source:") && l.contains(" error: "));
	}

	boolean writesDhDepth(int @Nullable [] formats) {
		return formats != null && formats.length == 2 && ShadeDh.writesAo(this.name, this.registryFragment, formats);
	}

	private boolean acceptsFormats(int[] formats) {
		return formats.length == this.colorTargets
			|| this.colorTargets == 1 && formats.length == 2 && ShadeDh.aoTarget(formats)
			|| ShadeBindings.ON && this.colorTargets == 1 && ShadeMsl.particleFormats(formats)
			|| mcopt.metal.shade.ShadeExperimental.PTGI && this.colorTargets == 1 && mcopt.metal.shade.ShadePixelGi.captureFormats(formats);
	}

	/** state() for the MetalTerrain pulled twin. */
	long pulledState(int @Nullable [] formats) {
		if (formats == null || this.info == null || !acceptsFormats(formats)) return this.pulled;
		try {
			long v = this.variant(formats, true, true);
			return v != 0 ? v : this.pulled;
		} catch (RuntimeException e) {
			if (FAILED_VARIANTS.add(this.name + "+p")) System.out.println("mcopt-metal: no pulled variant of " + this.name + ": " + firstLine(e));
			return this.pulled;
		}
	}

	private static final java.util.Set<String> FAILED_VARIANTS = java.util.concurrent.ConcurrentHashMap.newKeySet();

	/** The message's first line, then the compiler's first error: Metal lists its warnings first, so the first line alone can be one. */
	private static String firstLine(RuntimeException e) {
		String message = String.valueOf(e.getMessage()), first = message.lines().findFirst().orElse("");
		if (first.contains("error:")) return first;
		return message.lines().filter(l -> l.contains("error:")).findFirst().map(l -> first + " ... " + l.strip()).orElse(first);
	}

	/** The variant for formats (null: this pipeline's own) with tag on the first one, or 0 while the background still builds it. */
	private long background(int @Nullable [] formats, boolean depth, int tag) {
		if (this.info == null) return 0;
		int[] tagged = formats != null ? formats.clone() : new int[] {colorPixelFormat(this.info, 0)};
		tagged[0] |= tag;
		String key = java.util.Arrays.toString(tagged) + (depth ? "+d" : "");
		synchronized (this) {
			long v = this.cachedVariant(tagged, depth, false, false);
			if (v != 0) return v;
			if (!acceptsFormats(tagged) || !this.started.add(key)) return 0;
		}
		Runnable build = () -> {
			try {
				this.variant(tagged, depth, false);
			} catch (RuntimeException e) {
				if (FAILED_VARIANTS.add(this.name + key)) System.out.println("mcopt-metal: no " + key + " variant of " + this.name + ": " + firstLine(e));
			}
		};
		if (!mcopt.metal.shade.ShadeCompile.background(build)) build.run();
		return 0;
	}

	private final java.util.Set<String> started = new java.util.HashSet<>(2); // (background: under this pipeline's lock)

	/**
	 * Builds the variants MetalShaderRegistry asks to have ready (prewarmFormats), on the compile thread, so the first
	 * frame that needs one doesn't stall the render thread compiling it.
	 */
	private void prewarm() {
		int[][] sets = MetalShaderRegistry.prewarmFormats(this.name);
		if (sets == null || this.info == null) return;
		for (int i = 0; i < this.info.colorTargetStates().size(); i++) {
			// RGBA8Unorm targets only (what the game's main target is)
			if (this.info.colorTargetStates().get(i) == null || colorPixelFormat(this.info, i) != 70) return;
		}
		MetalShaderRegistry.PrewarmRunner runner = MetalShaderRegistry.prewarmRunner();
		if (runner != null) {
			this.prewarm(sets, runner);
			return;
		}
		for (int[] formats : sets) {
			if (formats == null || !acceptsFormats(formats)) continue;
			this.state(formats, true, true);
			if (this.withoutDepth != 0) this.state(formats, false);
			if (this.pulled != 0) this.pulledState(formats);
		}
	}

	/**
	 * (mcopt-shade) The loop above with its builds handed to runner (ShadeCompile's pool), several at once: the Sodium
	 * translucent terrain alone has 24 lean variants of the water fragment, ~0.8 s each with Metal's shader cache cold. A
	 * build that failed is made again alone through state() / pulledState(), exactly as the loop does it: a real error fails
	 * again and is logged as before, and a build that only failed because another compile crashed Metal's compiler service
	 * meanwhile (XPC_ERROR_CONNECTION_INTERRUPTED fails the requests in flight with it) gets its variant after all.
	 */
	private void prewarm(int[][] sets, MetalShaderRegistry.PrewarmRunner runner) {
		List<Runnable> builds = new java.util.ArrayList<>(), again = new java.util.ArrayList<>();
		for (int[] formats : sets) {
			if (formats == null || !acceptsFormats(formats)) continue;
			builds.add(() -> this.variant(formats, true, false, true));
			again.add(() -> this.state(formats, true, true));
			if (this.withoutDepth != 0) {
				builds.add(() -> this.variant(formats, false, false));
				again.add(() -> this.state(formats, false));
			}
			if (this.pulled != 0) {
				builds.add(() -> this.variant(formats, true, true));
				again.add(() -> this.pulledState(formats));
			}
		}
		for (int failed : runner.runAll(builds)) again.get(failed).run();
	}

	@Override
	public boolean isClosed() {
		return this.closed;
	}

	@Override
	public void close() {
		if (!this.closed) {
			this.closed = true;
			this.encoder.releaseLater(this.withDepth);
			if (this.withoutDepth != 0) this.encoder.releaseLater(this.withoutDepth);
			if (this.pulled != 0) this.encoder.releaseLater(this.pulled);
			this.encoder.releaseLater(this.depthState);
			synchronized (this) {
				for (Variant variant : this.variants) this.encoder.releaseLater(variant.pso);
				this.variants.clear();
			}
		}
	}

	/** Native.pipelineNew, counted per frame by the frame log (-Dmcopt.own.int.frameLog). */
	private static long pipelineNewCounted(long ctx, long vlib, long vname, long flib, long fname, long desc, long err, int errLength) {
		if (FrameLog.ON) FrameLog.op(FrameLog.PIPELINES, 1);
		return Native.pipelineNew(ctx, vlib, vname, flib, fname, desc, err, errLength);
	}
}
