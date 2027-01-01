package mcopt.metal;

import com.mojang.renderpearl.api.GpuFormat;
import com.mojang.renderpearl.api.textures.GpuTexture;
import com.mojang.renderpearl.api.textures.GpuTextureView;
import com.mojang.renderpearl.backend.common.BaseGpuTexture;
import com.mojang.renderpearl.backend.common.BaseGpuTextureView;
import org.joml.Vector4fc;
import org.jspecify.annotations.Nullable;

class MetalTexture extends BaseGpuTexture {
	final long handle;
	/** The encoder log: the submit this texture was last bound in (cold binds: not in the last 30). */
	long encLastBind = -1000;
	/** -Dmcopt.metal.residentAnim: in the animation frames' residency set (removed before release), and its bytes. */
	boolean resident;
	long residentBytes;
	/** Created with ShaderWrite usage (a compute kernel may write it). */
	boolean shaderWrite;
	/**
	 * DH 3.5's face records (ShadeDh.quadRecords): the MTLBuffer the texture lies on, texel after texel; 0 for every other texture.
	 * Written through the buffer (MetalEncoder.writeToTexture) and bound as one where our vertex stage reads it.
	 */
	long recordBuffer;
	private final MetalEncoder encoder;
	private boolean closed;
	/**
	 * (26.4) Open views of this texture: the game may close a texture as soon as it made its view (OverlayTexture does), and
	 * the view keeps it alive, as the GL backend counts them; the MTLTexture is released when both are gone.
	 */
	private int views;

	/**
	 * A clear that hasn't touched memory yet. Tile GPUs pay a full framebuffer write for a standalone clear and another
	 * read when the next pass loads it; folding the clear into the next pass's load action costs nothing.
	 */
	@Nullable Vector4fc pendingColorClear;
	double pendingDepthClear = Double.NaN;

	MetalTexture(MetalEncoder encoder, long handle, @GpuTexture.Usage int usage, String label, GpuFormat format, int width, int height, int layers, int mips) {
		super(usage, label, format, width, height, layers, mips);
		this.encoder = encoder;
		this.handle = handle;
	}

	boolean hasPendingClear() {
		return this.pendingColorClear != null || !Double.isNaN(this.pendingDepthClear);
	}

	@Override
	public boolean isClosed() {
		return this.closed;
	}

	@Override
	public void close() {
		if (!this.closed) {
			this.closed = true;
			if (this.views == 0) this.release();
		}
	}

	private void release() {
		if (this.resident) {
			Native.textureResident(this.encoder.ctx, this.handle, 0);
			MetalDevice.residentReleased(this);
		}
		this.encoder.releaseLater(this.handle);
	}

	private void viewClosed() {
		if (--this.views == 0 && this.closed) this.release();
	}

	static final class View extends BaseGpuTextureView {
		final long handle;
		private final boolean ownsHandle;
		private final MetalEncoder encoder;
		private boolean closed;

		View(MetalEncoder encoder, MetalTexture texture, int baseMip, int mips) {
			super(texture, baseMip, mips);
			this.encoder = encoder;
			// A view of the whole texture is the texture itself; only sub-ranges need a real MTLTexture view.
			this.ownsHandle = baseMip != 0 || mips != texture.getMipLevels();
			this.handle = this.ownsHandle ? Native.textureView(texture.handle, baseMip, mips) : texture.handle;
			texture.views++;
		}

		MetalTexture metalTexture() {
			return (MetalTexture) this.texture();
		}

		/** (26.4) The view's own state: it keeps its texture alive after the texture is closed (MetalTexture.views). */
		@Override
		public boolean isClosed() {
			return this.closed;
		}

		@Override
		public void close() {
			if (!this.closed) {
				this.closed = true;
				if (this.ownsHandle) this.encoder.releaseLater(this.handle);
				this.metalTexture().viewClosed();
			}
		}
	}

	static MetalTexture of(GpuTextureView view) {
		return (MetalTexture) view.texture();
	}
}
