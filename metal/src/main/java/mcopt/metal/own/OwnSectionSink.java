package mcopt.metal.own;

import com.mojang.blaze3d.vertex.SectionBufferBuilder;
import com.mojang.blaze3d.vertex.VertexConsumer;
import mcopt.metal.mixin.own.OwnSectionBuilderAccess;
import net.minecraft.client.model.geom.builders.UVPair;
import net.minecraft.client.resources.model.geometry.BakedQuad;
import net.minecraft.core.Direction;
import net.minecraft.util.ARGB;
import org.joml.Vector3f;

/**
 * (26.4) The own mesher's translucent layer when the game draws it (improved transparency without native shading, or
 * -Dmcopt.own.translucent=false): the game's per-face section format (SectionBufferBuilder). Block model quads and fluid faces go in
 * as the game writes them (SectionBufferBuilder.addQuad / addFluidQuad, exact); this sink takes what still comes as BLOCK-format
 * vertices (Fabric API renderer models, OwnFrapi) and writes each four as one face: the corners relative to the block they start in,
 * one colour (the corners' per-channel maximum) and a brightness per corner (each corner's brightest channel against it), which is
 * exact for colours that are one tint times a brightness, as the game's own are.
 */
final class OwnSectionSink implements VertexConsumer {
	private final SectionBufferBuilder builder;
	private final float[] p = new float[12], uv = new float[8];
	private final int[] color = new int[4], light = new int[4];
	private float nx, ny, nz;
	private int n;

	OwnSectionSink(SectionBufferBuilder builder) {
		this.builder = builder;
	}

	@Override
	public void addVertex(float x, float y, float z, int color, float u, float v, int overlayCoords, int lightCoords, float nx, float ny, float nz) {
		int k = this.n;
		this.p[k * 3] = x;
		this.p[k * 3 + 1] = y;
		this.p[k * 3 + 2] = z;
		this.uv[k * 2] = u;
		this.uv[k * 2 + 1] = v;
		this.color[k] = color;
		this.light[k] = lightCoords;
		if (k == 0) {
			this.nx = nx;
			this.ny = ny;
			this.nz = nz;
		}
		if (k < 3) {
			this.n = k + 1;
			return;
		}
		this.n = 0;
		this.face();
	}

	private void face() {
		float[] p = this.p;
		float minX = Math.min(Math.min(p[0], p[3]), Math.min(p[6], p[9])), minY = Math.min(Math.min(p[1], p[4]), Math.min(p[7], p[10])),
			minZ = Math.min(Math.min(p[2], p[5]), Math.min(p[8], p[11]));
		// (the face origin is packed at 1/15 of a block over 0..16: a whole block in the section, the corners relative to it)
		int ox = Math.clamp((int) Math.floor(minX), 0, 15), oy = Math.clamp((int) Math.floor(minY), 0, 15), oz = Math.clamp((int) Math.floor(minZ), 0, 15);
		int a = 0, r = 0, g = 0, b = 0;
		for (int c : this.color) {
			a = Math.max(a, ARGB.alpha(c));
			r = Math.max(r, ARGB.red(c));
			g = Math.max(g, ARGB.green(c));
			b = Math.max(b, ARGB.blue(c));
		}
		int tint = ARGB.color(a, r, g, b), top = Math.max(r, Math.max(g, b));
		int brightness = 0;
		long lightPacked = 0;
		for (int v = 0; v < 4; v++) {
			int c = this.color[v];
			int bv = top == 0 ? 255 : Math.min(255, Math.max(ARGB.red(c), Math.max(ARGB.green(c), ARGB.blue(c))) * 255 / top);
			brightness |= bv << 8 * v;
			int l = this.light[v];
			lightPacked |= (long) (l & 0xFF | l >>> 8 & 0xFF00) << 16 * v;
		}
		BakedQuad quad = new BakedQuad(
			new Vector3f(p[0] - ox, p[1] - oy, p[2] - oz), new Vector3f(p[3] - ox, p[4] - oy, p[5] - oz),
			new Vector3f(p[6] - ox, p[7] - oy, p[8] - oz), new Vector3f(p[9] - ox, p[10] - oy, p[11] - oz),
			UVPair.pack(this.uv[0], this.uv[1]), UVPair.pack(this.uv[2], this.uv[3]), UVPair.pack(this.uv[4], this.uv[5]), UVPair.pack(this.uv[6], this.uv[7]),
			Direction.getApproximateNearest(this.nx, this.ny, this.nz), null);
		((OwnSectionBuilderAccess) this.builder).mcopt$addFace(quad, ox, oy, oz, tint, brightness, lightPacked);
	}

	private static UnsupportedOperationException unsupported() {
		return new UnsupportedOperationException("own mesh section sink: BLOCK-format addVertex only");
	}

	@Override
	public VertexConsumer addVertex(float x, float y, float z) {
		throw unsupported();
	}

	@Override
	public VertexConsumer setColor(int r, int g, int b, int a) {
		throw unsupported();
	}

	@Override
	public VertexConsumer setColor(int color) {
		throw unsupported();
	}

	@Override
	public VertexConsumer setUv(float u, float v) {
		throw unsupported();
	}

	@Override
	public VertexConsumer setUv1(int u, int v) {
		throw unsupported();
	}

	@Override
	public VertexConsumer setUv2(int u, int v) {
		throw unsupported();
	}

	@Override
	public VertexConsumer setUv3(float u, float v) {
		throw unsupported();
	}

	@Override
	public VertexConsumer setNormal(float x, float y, float z) {
		throw unsupported();
	}

	@Override
	public VertexConsumer setLineWidth(float width) {
		throw unsupported();
	}
}
