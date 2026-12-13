// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// MetalFX energy (mcopt.shade.ptgi.test.metalfxEnergy, off by default; mcgimetalfxenergy.h). Apple's denoiser keeps less
// light than it is given where the light arrives as rare bright samples (a lamp-lit room loses about a fifth): its response
// is not linear in the input. These two kernels give the light back at low frequency. The first sums the raw and the
// denoised light of each 32x32 tile of the trace grid and keeps a running mean of both per tile; the second scales the
// denoised image by the ratio of the two, taken over the 4x4 tiles around each texel with tent weights, so the scale is
// a smooth field about 64 texels wide and the denoiser's own detail is left as it is.

struct GiEnergyParams {
	uint2 size, tiles;
	float rate;   // the running mean's weight for this frame (1 on a reset)
	float lowest; // a tile darker than this keeps the scale 1
	float least, most; // the scale's range
};

constant uint GI_ENERGY_TILE = 32; // a multiple of 16, the threadgroup's side
constant float GI_ENERGY_RESTART = 3; // the frames a tile's running means keep after its light has changed

// One threadgroup of 16x16 per tile: the tile's raw and denoised luminance summed over its valid texels, then the tile's
// running means (x raw, y denoised; z the frames they hold, 0 where the tile has no traced texel; w the texels behind this
// frame's means). The tiles stay where
// they are on the grid while the view moves: what the ratio measures, how much of the light comes in rare bright samples
// there, changes slowly across the view (reprojecting the tiles by the camera's motion did no better under a pan).
kernel void gi_metalfx_energy_tiles(constant GiEnergyParams &e [[buffer(0)]], device float4 *tiles [[buffer(1)]],
                                    texture2d<half, access::read> raw [[texture(0)]],
                                    texture2d<half, access::read> denoised [[texture(1)]],
                                    uint2 tile [[threadgroup_position_in_grid]], uint2 lane [[thread_position_in_threadgroup]],
                                    uint index [[thread_index_in_threadgroup]], uint simd [[simdgroup_index_in_threadgroup]],
                                    uint simdLane [[thread_index_in_simdgroup]]) {
	threadgroup float3 partial[8];
	float3 sums = 0;
	for (uint k = 0; k < GI_ENERGY_TILE * GI_ENERGY_TILE / 256; k++) {
		uint2 xy = tile * GI_ENERGY_TILE + lane + 16 * uint2(k % (GI_ENERGY_TILE / 16), k / (GI_ENERGY_TILE / 16));
		if (any(xy >= e.size)) continue;
		half4 r = raw.read(xy);
		if (r.a < .5h) continue;
		const float3 luminance = float3(.2126, .7152, .0722);
		// (the MetalFX upscale trial, mcgimetalfxupscale.h: a denoised image at the render size is read where the texel sits)
		uint2 at = denoised.get_width() == e.size.x && denoised.get_height() == e.size.y ? xy
		         : uint2((float2(xy) + .5) * float2(denoised.get_width(), denoised.get_height()) / float2(e.size));
		sums += float3(dot(float3(max(r.rgb, 0.h)), luminance), dot(float3(max(denoised.read(at).rgb, 0.h)), luminance), 1);
	}
	sums = simd_sum(sums);
	if (simdLane == 0) partial[simd] = sums;
	threadgroup_barrier(mem_flags::mem_threadgroup);
	if (index != 0) return;
	float3 total = 0;
	for (uint i = 0; i < 8; i++) total += partial[i];
	uint at = tile.y * e.tiles.x + tile.x;
	if (total.z < 1) {
		tiles[at] = float4(0); // no traced texel: nothing to keep
		return;
	}
	float2 mean = total.xy / total.z;
	float4 kept = tiles[at];
	if (!all(isfinite(mean))) {
		// A non-finite sample (none is expected) must not reach the image: the tile keeps what it had, or stays empty.
		tiles[at] = e.rate < 1 && kept.z >= 1 && all(isfinite(kept)) ? kept : float4(0);
		return;
	}
	// A plain mean of the frames since the tile started, then a running mean of weight rate (z counts the frames, up to
	// 1 / rate), so the first frames after a reset do not stand for the tile for long. A reset starts every tile again
	// (and the first frame after allocation, whose buffer is undefined).
	float frames = e.rate < 1 && kept.z >= 1 ? min(kept.z + 1, 1 / e.rate) : 1;
	// The denoised light of the tile moving away from its running mean by more than a tenth (a lamp placed, broken or
	// switched; the view turning onto other surfaces) means the light's statistics there have changed, and with them
	// MetalFX's loss: the running means then keep at most the last few frames, so the scale follows within a few frames
	// instead of carrying the old loss over the new light for a second (an overshoot after a lamp change).
	if (frames > GI_ENERGY_RESTART && abs(mean.y - kept.y) > .1 * max(kept.y, 1e-12)) frames = GI_ENERGY_RESTART;
	// w: how many texels this frame's means stand on, which weighs the tile in the scale (a tile at the grid's edge or
	// mostly sky or mirror counts for less)
	tiles[at] = float4(frames > 1 ? mix(kept.xy, mean, 1 / frames) : mean, frames, total.z);
}

// The denoised image times the ratio of raw to denoised light around the texel, in place.
kernel void gi_metalfx_energy_apply(constant GiEnergyParams &e [[buffer(0)]], device const float4 *tiles [[buffer(1)]],
                                    texture2d<half, access::read_write> denoised [[texture(0)]], uint2 xy [[thread_position_in_grid]]) {
	uint2 size = uint2(denoised.get_width(), denoised.get_height());
	if (any(xy >= size)) return;
	// (the upscale trial: the render size's pixel at its place on the trace grid)
	float2 at = (all(size == e.size) ? float2(xy) + .5 : (float2(xy) + .5) * float2(e.size) / float2(size)) / float(GI_ENERGY_TILE) - .5;
	int2 first = int2(floor(at)) - 1;
	float2 sums = 0;
	for (int y = 0; y < 4; y++)
		for (int x = 0; x < 4; x++) {
			int2 t = first + int2(x, y);
			if (any(t < 0) || any(t >= int2(e.tiles))) continue;
			float2 d = abs(float2(t) - at);
			// tent weights, times the share of a quarter tile's texels behind the tile's means
			float w = max(0., 1. - d.x * .5) * max(0., 1. - d.y * .5);
			float4 kept = tiles[uint(t.y) * e.tiles.x + uint(t.x)];
			sums += w * float(kept.z > 0) * saturate(kept.w * (4. / float(GI_ENERGY_TILE * GI_ENERGY_TILE))) * kept.xy;
		}
	// One scale for the three channels: the correction changes brightness, never hue.
	float scale = sums.y > e.lowest ? clamp(sums.x / sums.y, e.least, e.most) : 1.;
	if (!isfinite(scale) || scale == 1.) return;
	half4 v = denoised.read(xy);
	if (!all(isfinite(v.rgb))) return;
	denoised.write(half4(half3(min(float3(v.rgb) * scale, 60000.)), v.a), xy);
}

// The MetalFX upscale trial (mc_gipixel_metalfx_upscale, mcgimetalfxupscale.h; replay only), feed 1: the traced light without
// its albedo, so the scaler sees the irradiance, which composition multiplies by the render size's material.
kernel void gi_metalfx_unlit(texture2d<half, access::read> raw [[texture(0)]], texture2d<half, access::read> albedo [[texture(1)]],
                             texture2d<half, access::write> unlit [[texture(2)]], uint2 xy [[thread_position_in_grid]]) {
	if (xy.x >= unlit.get_width() || xy.y >= unlit.get_height()) return;
	half4 r = raw.read(xy);
	float3 light = float3(max(r.rgb, 0.h)) / max(float3(albedo.read(xy).rgb), .01);
	unlit.write(half4(half3(min(light, 60000.)), r.a), xy);
}
