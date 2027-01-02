package mcopt.metal;

import com.mojang.renderpearl.api.buffers.GpuBuffer;
import com.mojang.renderpearl.api.buffers.GpuBufferSlice;
import com.mojang.renderpearl.api.commands.GpuQueryPool;
import com.mojang.renderpearl.api.commands.RenderPassDescriptor;
import com.mojang.renderpearl.api.pipeline.CompiledRenderPipeline;
import com.mojang.renderpearl.api.pipeline.IndexType;
import com.mojang.renderpearl.api.pipeline.UniformType;
import com.mojang.renderpearl.backend.api.BackendRenderPipeline;
import com.mojang.renderpearl.backend.api.RenderPassBackend;
import com.mojang.renderpearl.util.TextureViewAndSampler;
import java.nio.ByteBuffer;
import java.nio.IntBuffer;
import java.util.Arrays;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.Objects;
import java.util.function.Supplier;
import org.jspecify.annotations.Nullable;
import org.lwjgl.PointerBuffer;
import org.lwjgl.system.MemoryStack;
import org.lwjgl.system.MemoryUtil;

/**
 * Uniforms are bound lazily at the next draw, and only when the slot's content actually changed: the frontend re-sends
 * every uniform on each pipeline switch, but Metal's argument slots survive pipeline changes, so most of that is a no-op.
 */
final class MetalRenderPass implements RenderPassBackend {
	private static final int MAX_UNIFORMS = MetalConst.PUSH_CONSTANTS_INDEX;

	private final MetalEncoder encoder;
	private final long enc;
	private final int areaX, areaY, areaWidth, areaHeight;
	private @Nullable MetalPipeline pipeline;
	private final Object[] pending = new Object[MAX_UNIFORMS];
	private final Object[] bound = new Object[MAX_UNIFORMS];
	private int dirtyUpTo;
	/** Metal draw calls issued, multi-draws counted per element, and indices drawn (terrain multi-draws only counted while tracing); for the trace. */
	int draws;
	long indices;
	/** Texel buffers need an MTLTexture view per (buffer, range); build each once per pass. */
	private final Map<GpuBufferSlice, Long> texelViews = new HashMap<>();
	/** Last vertex buffer in slot 0, for MetalTerrain and MetalProbe. */
	private @Nullable GpuBufferSlice vertexBuffer0;
	/** Set while the current pipeline is Sodium terrain with a pulled twin: its draws go to MetalTerrain, not the encoder. */
	private @Nullable MetalPipeline recording;
	/** The frontend's index buffer, restored after MetalTerrain draws with its own. */
	private long indexHandle;
	private int indexInt;
	/** What the frontend set in the encoder besides uniforms, for MetalTerrain.OCC to put back after it splits the pass. */
	private final int[] scissor = new int[4];
	private final @Nullable GpuBufferSlice[] vertexBuffers = new GpuBufferSlice[4];
	private final byte[] pushConstants = new byte[128];
	private int pushConstantsLength;
	/** Native shading's water module took its scene copy in this pass (at the first translucent terrain pipeline). */
	private boolean waterCaptured;
	/** DH 3.4.1 submits a full-screen quad in Main, often without a separately labelled pass. */
	private boolean dhComposite;
	/** The uniform index of Sampler0 in a pipeline that takes entity PBR maps, else -1. */
	private int pbrSampler = -1;

	/** Whether the current subpass has a depth attachment (26.4: it can change at nextSubpass). */
	private boolean hasDepth;
	/** (26.4) A pass of several subpasses (vanilla's OIT): its descriptor and the current subpass; null for a single-subpass pass. */
	private @Nullable RenderPassDescriptor subpasses;
	private int subpass;
	/** (26.4) setViewport's rectangle, w 0 while it is the attachments' full size (what a new encoder has). */
	private final int[] viewport = new int[4];
	/** Shaderpack runtime: draws this pass's pipelines with its own (see MetalHooks); null on the backend's own path. */
	private final @Nullable PassDelegate delegate;
	/** With a delegate: the current pipeline's uniform slots (index -> slot, -1 unbound); null drops its draws. */
	private int @Nullable [] slots;

	/** A format redirect's color formats (MetalHooks.Redirect.formats): pipelines draw through their variants for them; null otherwise. */
	private int @Nullable [] formats;
	private boolean firstDhDraw;

	MetalRenderPass(MetalEncoder encoder, boolean hasDepth, int x, int y, int width, int height, @Nullable PassDelegate delegate, int @Nullable [] formats) {
		this.encoder = encoder;
		this.formats = formats;
		this.enc = encoder.enc;
		this.hasDepth = hasDepth;
		this.delegate = delegate;
		this.areaX = x;
		this.areaY = y;
		this.areaWidth = width;
		this.areaHeight = height;
		this.enableScissor(x, y, width, height);
	}

	/** (26.4) The encoder opened a pass of several subpasses with descriptor d: nextSubpass walks through them. */
	void subpasses(RenderPassDescriptor d) {
		this.subpasses = d;
		this.subpass = 0;
	}

	/**
	 * (26.4) The next subpass draws into its own attachments, in a render encoder of its own (MetalEncoder.beginSubpass), which has
	 * none of this one's state: the frontend sets a pipeline and its uniforms again, the rest binds again here.
	 */
	@Override
	public void nextSubpass() {
		RenderPassDescriptor d = this.subpasses;
		if (d == null || this.subpass + 1 >= d.layout().subpasses().size()) throw new IllegalStateException("No subpass after " + this.subpass);
		this.flushTerrain(false);
		this.hasDepth = this.encoder.beginSubpass(d, ++this.subpass);
		this.pipeline = null;
		this.dhComposite = false;
		this.pbrSampler = -1;
		this.recording = null;
		this.restoreAfterSplit();
	}

	@Override
	public void pushDebugGroup(Supplier<String> label) {
	}

	@Override
	public void popDebugGroup() {
	}

	@Override
	public void setPipeline(BackendRenderPipeline pipeline) {
		MetalPipeline p = (MetalPipeline) pipeline;
		// (issue #216) the shader's sky is drawn in this frame (static final false without shading)
		if (mcopt.metal.shade.ShadeConfig.HDR && mcopt.metal.shade.ShadeMsl.SKY.equals(p.name)) mcopt.metal.shade.ForeignSky.own();
		if (this.delegate != null) {
			this.pipeline = p;
			this.slots = this.delegate.setPipeline(this.enc, p, p.uniforms);
			Arrays.fill(this.pending, 0, p.uniforms.size(), null);
			Arrays.fill(this.bound, null);
			this.dirtyUpTo = p.uniforms.size();
			return;
		}
		boolean terrain = p.pulled != 0 && this.hasDepth, record = terrain && this.encoder.terrain.split;
		if (terrain) this.encoder.terrain.terrainPixels = (long) this.areaWidth * this.areaHeight;
		this.flushTerrain(record);
		if (this.encoder.tracing()) this.encoder.trace("  pipeline", p.name, "after draws:", this.draws, "triangles:", this.indices / 3);
		if (mcopt.metal.shade.water.ShadeWater.ON && this.hasDepth && !this.waterCaptured && mcopt.metal.shade.water.ShadeWater.translucentTerrain(p.name))
			this.captureWater();
		this.pipeline = p;
		this.dhComposite = p.dhComposite && this.hasDepth && mcopt.metal.shade.ShadeBindings.ON;
		this.recording = record ? p : null;
		if (mcopt.metal.shade.ShadeBindings.ON && mcopt.metal.shade.ShadeEntity.PBR) {
			this.pbrSampler = -1;
			if (mcopt.metal.shade.ShadeEntity.wantsMaps(p.name, this.formats)) {
				for (int i = 0; i < p.uniforms.size(); i++) {
					if (!p.uniforms.get(i).name().equals("Sampler0")) continue;
					this.pbrSampler = i;
					this.bound[i] = null; // same Sampler0 as a previous pipeline, different companion bindings
					break;
				}
			}
		}
		this.bindPipeline(p);
		Arrays.fill(this.pending, 0, p.uniforms.size(), null);
		this.dirtyUpTo = p.uniforms.size();
	}

	/**
	 * Far terrain (mcopt.metal.lod, -Dmcopt.lod) encoded its own draw into this pass and left its pipeline state behind: set the
	 * current pipeline's state again (the game's next draw may come without a setPipeline). Its own resources sit in slots no
	 * pipeline here binds, so the uniforms stay as they are.
	 */
	void reapplyPipeline() {
		// native shading's globals again: far terrain may have opened encoders of its own, and our own near terrain's draws bind
		// some vertex slots of theirs over them (even in a pass that has no pipeline set yet)
		if (mcopt.metal.shade.ShadeBindings.ON) mcopt.metal.shade.ShadeBindings.bind(this.encoder.ctx, this.enc);
		MetalPipeline p = this.pipeline;
		if (p == null) return;
		if (this.delegate != null) {
			this.slots = this.delegate.setPipeline(this.enc, p, p.uniforms);
			return;
		}
		this.bindPipeline(p);
	}

	private void bindPipeline(MetalPipeline p) {
		long state = p.state(this.formats, this.hasDepth);
		if (state == 0 && this.formats != null && mcopt.metal.shade.dh.ShadeDh.aoTarget(this.formats)) {
			this.encoder.dropDhDepth();
			this.formats = null;
			this.restoreBindingsAfterSplit();
			state = p.state(null, this.hasDepth);
		}
		this.firstDhDraw = p.writesDhDepth(this.formats);
		Native.pipeline(this.enc, state, this.hasDepth ? p.depthState : 0, p.cull ? 1 : 0, p.wireframe ? 1 : 0, p.depthBiasConstant, p.depthBiasSlope, p.primitive);
	}

	/** Called by the encoder when the frontend ends the pass. */
	void end() {
		this.flushTerrain(false);
		if (this.delegate != null) this.delegate.end(this.enc);
		// (26.4) a pass that set a viewport leaves the full one behind: the next pass may continue this render encoder
		if (this.viewport[2] > 0) Native.viewport(this.enc, 0, 0, 0, 0);
	}

	private boolean beforeDraw(int count) {
		if (this.delegate != null) return this.slots != null && this.delegate.beforeDraw(this.enc);
		if (this.firstDhDraw && count > 0) {
			this.firstDhDraw = false;
			mcopt.metal.shade.ShadePost.dhOpaqueDraw();
		}
		return true;
	}

	/**
	 * Draws the Sodium terrain recorded under the current pipeline, then puts back what that draw changed. more: the next
	 * pipeline is pulled terrain too, so MetalTerrain.OCC's split can wait for its flush and serve both (Sodium's terrain
	 * pipelines only multi-draw, which is recorded, so nothing is encoded in between).
	 */
	private void flushTerrain(boolean more) {
		MetalPipeline p = this.recording;
		if (p == null) return;
		this.encoder.terrain.flush(this.enc, p, (GpuBufferSlice) Objects.requireNonNull(this.bound[uniform(p, "u_Globals")]), this.areaWidth, this.areaHeight,
			this.restorer(p));
		if (!more) this.encoder.terrain.split(this.enc, this::rebind);
		if (this.indexHandle != 0) Native.index(this.enc, this.indexHandle, this.indexInt);
		Arrays.fill(this.bound, MetalTerrain.QUADS_SLOT, MetalTerrain.ARENAS_SLOT + 1, null);
		this.recording = null;
	}

	/**
	 * Someone outside the backend split this pass (ended its render encoder and reopened it on the same attachments, as our
	 * own near terrain's occlusion does): the reopened encoder has no state, so everything the frontend set binds again
	 * (uniforms at the next draw, the rest now).
	 */
	void restoreAfterSplit() {
		this.restoreBindingsAfterSplit();
		this.reapplyPipeline();
	}

	private void restoreBindingsAfterSplit() {
		Arrays.fill(this.bound, null);
		for (int i = this.pending.length - 1; i >= 0; i--) {
			if (this.pending[i] != null) {
				this.dirtyUpTo = Math.max(this.dirtyUpTo, i + 1);
				break;
			}
		}
		Native.scissor(this.enc, this.scissor[0], this.scissor[1], this.scissor[2], this.scissor[3]);
		if (this.viewport[2] > 0) Native.viewport(this.enc, this.viewport[0], this.viewport[1], this.viewport[2], this.viewport[3]);
		for (int slot = 0; slot < this.vertexBuffers.length; slot++) {
			GpuBufferSlice vb = this.vertexBuffers[slot];
			if (vb != null) Native.vertexBuffer(this.enc, MetalConst.VERTEX_BUFFER_BASE + slot, this.encoder.use(vb.buffer()).handle, vb.offset());
		}
		if (this.indexHandle != 0) Native.index(this.enc, this.indexHandle, this.indexInt);
		if (this.pushConstantsLength > 0) {
			try (MemoryStack stack = MemoryStack.stackPush()) {
				ByteBuffer bytes = stack.malloc(this.pushConstantsLength).put(this.pushConstants, 0, this.pushConstantsLength).flip();
				Native.bytes(this.enc, MetalConst.PUSH_CONSTANTS_INDEX, MemoryUtil.memAddress(bytes), this.pushConstantsLength);
			}
		}
	}

	/**
	 * Both setPipeline and OwnTerrain.drawTranslucent install their own pipeline immediately after capture.
	 * The native reopen hook already bound shade, water and lights. Only the frontend bindings need restoring.
	 */
	void captureWater() {
		if (!mcopt.metal.shade.water.ShadeWater.ON || !this.hasDepth || this.waterCaptured || this.delegate != null) return;
		this.waterCaptured = true;
		if (mcopt.metal.shade.water.ShadeWater.capture(this.encoder.ctx, this.enc)) this.restoreBindingsAfterSplit();
	}

	/** After MetalTerrain split the pass: the reopened encoder has none of the frontend's state, so bind it all again. */
	private void rebind() {
		Arrays.fill(this.bound, null);
		this.dirtyUpTo = Objects.requireNonNull(this.pipeline).uniforms.size();
		this.bindUniforms(0);
		Native.scissor(this.enc, this.scissor[0], this.scissor[1], this.scissor[2], this.scissor[3]);
		if (this.viewport[2] > 0) Native.viewport(this.enc, this.viewport[0], this.viewport[1], this.viewport[2], this.viewport[3]);
		for (int slot = 0; slot < this.vertexBuffers.length; slot++) {
			GpuBufferSlice vb = this.vertexBuffers[slot];
			if (vb != null) Native.vertexBuffer(this.enc, MetalConst.VERTEX_BUFFER_BASE + slot, this.encoder.use(vb.buffer()).handle, vb.offset());
		}
		if (this.pushConstantsLength == 0) return;
		try (MemoryStack stack = MemoryStack.stackPush()) {
			ByteBuffer bytes = stack.malloc(this.pushConstantsLength).put(this.pushConstants, 0, this.pushConstantsLength).flip();
			Native.bytes(this.enc, MetalConst.PUSH_CONSTANTS_INDEX, MemoryUtil.memAddress(bytes), this.pushConstantsLength);
		}
	}

	/** Binds again what p's draws are bound with now (its uniforms and the scissor), for MetalTerrain to draw more of them after a split. */
	private Runnable restorer(MetalPipeline p) {
		Object[] values = Arrays.copyOf(this.bound, p.uniforms.size());
		int[] scissor = this.scissor.clone();
		return () -> {
			for (int i = 0; i < values.length; i++) this.bindUniform(p.uniforms.get(i), i, values[i]);
			Native.scissor(this.enc, scissor[0], scissor[1], scissor[2], scissor[3]);
		};
	}

	private static int uniform(MetalPipeline p, String name) {
		for (int i = 0; i < p.uniforms.size(); i++) {
			if (p.uniforms.get(i).name().equals(name)) return i;
		}
		throw new IllegalStateException(p.name + " has no uniform " + name);
	}

	@Override
	public void setUniform(int index, @Nullable Object value) {
		this.pending[index] = value;
		this.dirtyUpTo = Math.max(this.dirtyUpTo, index + 1);
	}

	@Override
	public void pushConstants(ByteBuffer value) {
		if (this.recording != null) {
			this.encoder.terrain.pushConstants(MemoryUtil.memAddress(value), value.remaining());
			return;
		}
		Native.bytes(this.enc, MetalConst.PUSH_CONSTANTS_INDEX, MemoryUtil.memAddress(value), value.remaining());
		if ((MetalTerrain.OCC || this.formats != null && this.formats.length == 2 && mcopt.metal.shade.dh.ShadeDh.aoTarget(this.formats)) && value.remaining() <= this.pushConstants.length) {
			this.pushConstantsLength = value.remaining();
			value.get(value.position(), this.pushConstants, 0, this.pushConstantsLength);
		}
	}

	/** (26.4) Nothing in the game sets one; kept for the next render encoder of a split (restoreAfterSplit, rebind). */
	@Override
	public void setViewport(int x, int y, int width, int height) {
		Native.viewport(this.enc, x, y, width, height);
		this.viewport[0] = x;
		this.viewport[1] = y;
		this.viewport[2] = width;
		this.viewport[3] = height;
	}

	@Override
	public void enableScissor(int x, int y, int width, int height) {
		Native.scissor(this.enc, x, y, width, height);
		this.scissor[0] = x;
		this.scissor[1] = y;
		this.scissor[2] = width;
		this.scissor[3] = height;
	}

	@Override
	public void disableScissor() {
		this.enableScissor(this.areaX, this.areaY, this.areaWidth, this.areaHeight);
	}

	@Override
	public void setVertexBuffer(int slot, @Nullable GpuBufferSlice vertexBuffer) {
		if (vertexBuffer == null) return;
		if (MetalConst.VERTEX_BUFFER_BASE + slot > 30) throw new IllegalArgumentException("Metal backend supports vertex buffer slots 0-3, got " + slot);
		if (slot == 0) this.vertexBuffer0 = vertexBuffer;
		if (this.recording != null) return;
		Native.vertexBuffer(this.enc, MetalConst.VERTEX_BUFFER_BASE + slot, this.encoder.use(vertexBuffer.buffer()).handle, vertexBuffer.offset());
		this.vertexBuffers[slot] = vertexBuffer;
	}

	@Override
	public void setIndexBuffer(GpuBuffer indexBuffer, IndexType indexType) {
		this.indexHandle = this.encoder.use(indexBuffer).handle;
		this.indexInt = indexType == IndexType.INT ? 1 : 0;
		Native.index(this.enc, this.indexHandle, this.indexInt);
	}

	private void bindUniforms(int drawCount) {
		this.draws += drawCount;
		if (this.dirtyUpTo == 0) return;
		if (MetalEncoder.LAZY_CLEARS) {
			// a texture still pending its deferred clear is about to be sampled: write the clear first (splits this pass, then everything binds again)
			for (int i = 0; i < this.dirtyUpTo; i++) {
				if (this.pending[i] instanceof TextureViewAndSampler ts && ts.view() instanceof MetalTexture.View v && v.metalTexture().hasPendingClear()) {
					this.encoder.flushClearInPass(v.metalTexture());
				}
			}
		}
		List<CompiledRenderPipeline.CreateInfo.Uniform> uniforms = Objects.requireNonNull(this.pipeline).uniforms;
		for (int i = 0; i < this.dirtyUpTo && i < uniforms.size(); i++) {
			Object value = this.pending[i];
			if (value == null) throw new IllegalStateException("Missing uniform " + uniforms.get(i).name());
			if (value.equals(this.bound[i])) continue;
			this.bound[i] = value;
			this.bindUniform(uniforms.get(i), i, value);
		}
		this.dirtyUpTo = 0;
	}

	private void bindUniform(CompiledRenderPipeline.CreateInfo.Uniform uniform, int index, Object value) {
		int i = index;
		if (this.delegate != null) {
			if (this.slots == null || index >= this.slots.length || this.slots[index] < 0) return;
			i = this.slots[index];
		}
		switch (uniform.type()) {
			case UNIFORM_BUFFER -> {
				GpuBufferSlice slice = (GpuBufferSlice) value;
				Native.buffer(this.enc, i, this.encoder.use(slice.buffer()).handle, slice.offset());
			}
			case COMBINED_IMAGE_SAMPLER -> {
				TextureViewAndSampler ts = (TextureViewAndSampler) value;
				long records = ((MetalTexture.View) ts.view()).metalTexture().recordBuffer;
				if (records != 0 && this.delegate == null && Objects.requireNonNull(this.pipeline).registryVertex) { // dh_terrain.vs reads the buffer
					Native.buffer(this.enc, i, records, 0);
					return;
				}
				Native.texture(this.enc, i, ((MetalTexture.View) ts.view()).handle, ((MetalSampler) ts.sampler()).handle());
				if (this.encoder.encLogOn()) this.encoder.encBind(((MetalTexture.View) ts.view()).metalTexture());
				if (this.delegate != null) this.delegate.texture(this.enc, i, ts.view());
				else if (mcopt.metal.shade.ShadeBindings.ON && mcopt.metal.shade.ShadeEntity.PBR && index == this.pbrSampler) {
					long[] maps = mcopt.metal.shade.ShadeEntityPbr.maps(((MetalTexture.View) ts.view()).metalTexture());
					for (int m = 0; m < maps.length; m++) Native.texture(this.enc, 40 + m, maps[m], 0);
				}
			}
			case TEXEL_BUFFER -> {
				GpuBufferSlice slice = (GpuBufferSlice) value;
				var format = Objects.requireNonNull(uniform.gpuFormat());
				long view = TexelViews.ON && TexelViews.active ? TexelViews.get(this.encoder, slice, MetalConst.pixelFormat(format), format.blockSize()) // opt-in
					: this.texelViews.computeIfAbsent(slice, s -> {
					long handle = Native.textureBuffer(this.encoder.ctx, this.encoder.use(s.buffer()).handle, MetalConst.pixelFormat(format), s.offset(),
						s.length(), format.blockSize());
					this.encoder.releaseLater(handle);
					return handle;
				});
				Native.texture(this.enc, i, view, 0);
			}
			// (26.4) an attachment an earlier subpass drew (vanilla's OIT): that subpass's encoder stored it, this one samples it as
			// a texture (SPIRV-Cross reads a subpassInput at the fragment's position)
			case INPUT_ATTACHMENT -> Native.texture(this.enc, i, ((MetalTexture.View) value).handle, 0);
		}
	}

	@Override
	public void drawIndexed(int indexCount, int instanceCount, int firstIndex, int vertexOffset, int firstInstance) {
		if (!this.beforeDraw(instanceCount > 0 ? indexCount : 0)) return;
		this.bindUniforms(1);
		this.indices += (long) indexCount * instanceCount;
		String name = Objects.requireNonNull(this.pipeline).name;
		boolean clouds = name.equals("minecraft:pipeline/clouds") || name.equals("minecraft:pipeline/clouds_flat"); // (26.3: flat_clouds)
		// native shading's volumetric clouds (M3) replace vanilla's: their draw is skipped (static final false without shading)
		if (clouds && mcopt.metal.shade.clouds.ShadeClouds.ON && mcopt.metal.shade.clouds.ShadeClouds.replacesVanilla()) return;
		if (this.encoder.terrain.split && clouds && instanceCount == 1 && firstIndex == 0 && vertexOffset == 0 && this.drawClouds(indexCount / 6)) return;
		if (indexCount <= 0 || instanceCount <= 0) return; // an empty draw (Metal's validation rejects zero counts)
		Native.drawIndexed(this.enc, indexCount, instanceCount, firstIndex, vertexOffset, firstInstance);
		if (this.dhComposite) mcopt.metal.shade.ShadePost.dhCompositeDrawn(this.formats != null);
		MetalDrawTap.Listener tap = MetalDrawTap.listener;
		MetalDrawTap.EntityListener entityTap = MetalDrawTap.entityListener;
		if (this.formats != null && (tap != null || entityTap != null))
			this.tap(tap, instanceCount == 1 && firstInstance == 0 ? entityTap : null, Objects.requireNonNull(this.pipeline), indexCount, firstIndex, vertexOffset);
	}

	/**
	 * MetalDrawTap: a quad draw of a format-redirected pass (native shading's HDR world) reported with its vertices' buffer and
	 * byte offset, quad count and "Sampler0" texture. The quads are vertexOffset.. + indexCount / 6 * 4 (the game's sequential
	 * quad indices, or a sorted permutation of the same quads).
	 */
	private void tap(MetalDrawTap.Listener tap, MetalDrawTap.EntityListener entityTap, MetalPipeline p, int indexCount, int firstIndex, int vertexOffset) {
		GpuBufferSlice vb = this.vertexBuffer0;
		if (p.tapUv < 0 || vb == null || this.delegate != null) return;
		if (!(this.bound[p.tapSampler] instanceof TextureViewAndSampler ts)) return;
		long buffer = this.encoder.use(vb.buffer()).handle;
		long offset = vb.offset() + (long)vertexOffset * p.tapStride;
		long skin = ((MetalTexture.View) ts.view()).handle;
		if (tap != null) tap.draw(p.name,buffer,offset,indexCount/6,p.tapStride,p.tapUv,skin);
		if (entityTap != null && p.tapActorCompatible && firstIndex >= 0 && firstIndex % 6 == 0 && indexCount % 6 == 0) {
			long firstQuad = (long)(firstIndex / 6) * 4;
			long start = offset + firstQuad * p.tapStride;
			long bytes = (long)(indexCount / 6) * 4 * p.tapStride;
			if (start >= vb.offset() && start - vb.offset() <= vb.length() - bytes)
				entityTap.draw(p.name, buffer, start, indexCount / 6, p.tapStride, p.tapUv, p.tapColor, skin);
		}
	}

	/**
	 * Vanilla's clouds, drawn from MetalTerrain.cullClouds' list: the same pixels, from only the faces that can be on screen.
	 * Only in frames that split, where it pays (ap5: 1080p spin 1156 -> 1175 fps); in plain ones its compute pass in the
	 * pre command buffer costs more than it saves (ap4: 3456x2234 spin 702 -> 714 fps without it).
	 */
	private boolean drawClouds(int faces) {
		MetalPipeline p = Objects.requireNonNull(this.pipeline);
		int at = uniform(p, "CloudFaces");
		MetalBuffer kept = this.encoder.terrain.cullClouds((GpuBufferSlice) this.bound[at], faces, (GpuBufferSlice) this.bound[uniform(p, "DynamicTransforms")],
			(GpuBufferSlice) this.bound[uniform(p, "Projection")], (GpuBufferSlice) this.bound[uniform(p, "CloudInfo")]);
		if (kept == null) return false;
		this.bindUniform(p.uniforms.get(at), at, kept.slice(MetalTerrain.CLOUD_FACES, MetalTerrain.cloudFacesLength(faces)));
		this.bound[at] = null; // so the next draw binds the frontend's faces again
		this.dirtyUpTo = Math.max(this.dirtyUpTo, at + 1);
		Native.drawIndexedIndirect(this.enc, kept.handle, 0, 1);
		return true;
	}

	@Override
	public void multiDrawIndexed(IntBuffer drawParameters, int instanceCount, int firstInstance, int drawCount) {
		if (!this.beforeDraw(instanceCount > 0 ? drawCount : 0)) return;
		this.bindUniforms(drawCount);
		Native.multiDrawIndexed(this.enc, MemoryUtil.memAddress(drawParameters), drawCount, instanceCount, firstInstance);
	}

	@Override
	public void multiDrawIndexed(PointerBuffer firstIndexOffsets, IntBuffer indexCounts, IntBuffer vertexOffsets, int drawCount) {
		if (!this.beforeDraw(drawCount)) return;
		this.bindUniforms(drawCount);
		if (this.encoder.tracing()) for (int i = 0; i < drawCount; i++) this.indices += indexCounts.get(indexCounts.position() + i);
		if (this.recording != null) {
			this.encoder.terrain.record(Objects.requireNonNull(this.vertexBuffer0), indexCounts, vertexOffsets, drawCount);
			return;
		}
		Native.multiDrawIndexedSeparate(this.enc, MemoryUtil.memAddress(firstIndexOffsets), MemoryUtil.memAddress(indexCounts),
			MemoryUtil.memAddress(vertexOffsets), drawCount);
	}

	@Override
	public void drawIndexedIndirect(GpuBufferSlice commands, int drawCount) {
		if (!this.beforeDraw(drawCount)) return;
		this.bindUniforms(drawCount);
		Native.drawIndexedIndirect(this.enc, this.encoder.use(commands.buffer()).handle, commands.offset(), drawCount);
	}

	@Override
	public void draw(int vertexCount, int instanceCount, int firstVertex, int firstInstance) {
		if (!this.beforeDraw(instanceCount > 0 ? vertexCount : 0)) return;
		this.bindUniforms(1);
		this.indices += (long) vertexCount * instanceCount;
		if (vertexCount <= 0 || instanceCount <= 0) return; // an empty draw (Metal's validation rejects zero counts)
		Native.draw(this.enc, vertexCount, instanceCount, firstVertex, firstInstance);
		if (this.dhComposite) mcopt.metal.shade.ShadePost.dhCompositeDrawn(this.formats != null);
	}

	@Override
	public void multiDraw(IntBuffer drawParameters, int instanceCount, int firstInstance, int drawCount) {
		if (!this.beforeDraw(instanceCount > 0 ? drawCount : 0)) return;
		this.bindUniforms(drawCount);
		Native.multiDraw(this.enc, MemoryUtil.memAddress(drawParameters), drawCount, instanceCount, firstInstance);
	}

	@Override
	public void multiDraw(IntBuffer firstVertices, IntBuffer vertexCounts, int drawCount) {
		if (!this.beforeDraw(drawCount)) return;
		this.bindUniforms(drawCount);
		Native.multiDrawSeparate(this.enc, MemoryUtil.memAddress(firstVertices), MemoryUtil.memAddress(vertexCounts), drawCount);
	}

	@Override
	public void drawIndirect(GpuBufferSlice commands, int drawCount) {
		if (!this.beforeDraw(drawCount)) return;
		this.bindUniforms(drawCount);
		Native.drawIndirect(this.enc, this.encoder.use(commands.buffer()).handle, commands.offset(), drawCount);
	}

	@Override
	public void writeTimestamp(GpuQueryPool pool, int index) {
	}
}
