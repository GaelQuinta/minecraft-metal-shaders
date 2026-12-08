// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// GI flicker meter (mcopt.shade.ptgi.flickerMeter, mcgiflicker.h). Reads one GI image and
// its own history, never anything the renderer uses, so the picture cannot change.
// Per texel: L is luminance, P the previous frame's L and R a running mean of L. A jump is
// |L - P| / max(R, floor), or / reference when the caller fixes one (the fixture's flash
// scenes). Counters are summed over the frame with one atomic per SIMD group.
struct GiFlickerParams {
	float floorLevel;  // R is floored here: a small share of the previous frame's mean
	float reference;   // > 0 replaces max(R, floor), as flashWindow's scene reference
	float rate;        // running mean update weight
	uint reset;        // no previous frame: count nothing but valid texels and energy
	uint outliers;     // compare with the filtered image at the same texel
	uint base;         // first counter of this image
	uint2 size;
};
// Counter layout of one image, as GI_FLICKER_* in mcgiflicker.h.
enum : uint {
	GI_FLICKER_VALID, GI_FLICKER_ENERGY, GI_FLICKER_COMPARED, GI_FLICKER_UP25, GI_FLICKER_UP50, GI_FLICKER_UP100,
	GI_FLICKER_DOWN25, GI_FLICKER_DOWN50, GI_FLICKER_DOWN100, GI_FLICKER_UP_ENERGY, GI_FLICKER_DOWN_ENERGY,
	GI_FLICKER_MAX_JUMP, GI_FLICKER_OUT8, GI_FLICKER_OUT32, GI_FLICKER_OUT8_ENERGY, GI_FLICKER_OUT32_ENERGY, GI_FLICKER_IMAGE
};
static float giFlickerLuma(half4 c) { return dot(float3(c.rgb), float3(.2126, .7152, .0722)); }
static void giFlickerAdd(device atomic_uint *counters, uint slot, uint value) {
	uint sum = simd_sum(value);
	if (simd_is_first() && sum) atomic_fetch_add_explicit(&counters[slot], sum, memory_order_relaxed);
}
static void giFlickerAdd(device atomic_uint *counters, uint slot, float value) {
	float sum = simd_sum(value);
	if (simd_is_first() && sum != 0)
		atomic_fetch_add_explicit(reinterpret_cast<device atomic_float *>(&counters[slot]), sum, memory_order_relaxed);
}
kernel void gi_flicker_meter(texture2d<half, access::read> image [[texture(0)]],
                             texture2d<float, access::read> before [[texture(1)]],
                             texture2d<float, access::write> after [[texture(2)]],
                             texture2d<half, access::read> filtered [[texture(3)]],
                             constant GiFlickerParams &m [[buffer(0)]], device atomic_uint *counters [[buffer(1)]],
                             uint2 xy [[thread_position_in_grid]]) {
	bool inside = all(xy < m.size);
	half4 c = inside ? image.read(xy) : half4(0);
	bool valid = inside && c.a > 0;
	float L = valid ? giFlickerLuma(c) : 0;
	float2 h = inside && !m.reset ? before.read(xy).xy : float2(-1, 0);
	bool compared = valid && h.x >= 0;
	float level = m.reference > 0 ? m.reference : max(h.y, m.floorLevel);
	float delta = compared ? L - h.x : 0, jump = compared ? abs(delta) / max(level, 1e-20) : 0;
	bool up = delta > 0;
	uint b = m.base;
	giFlickerAdd(counters, b + GI_FLICKER_VALID, uint(valid));
	giFlickerAdd(counters, b + GI_FLICKER_ENERGY, L);
	giFlickerAdd(counters, b + GI_FLICKER_COMPARED, uint(compared));
	giFlickerAdd(counters, b + GI_FLICKER_UP25, uint(up && jump > .25));
	giFlickerAdd(counters, b + GI_FLICKER_UP50, uint(up && jump > .5));
	giFlickerAdd(counters, b + GI_FLICKER_UP100, uint(up && jump > 1));
	giFlickerAdd(counters, b + GI_FLICKER_DOWN25, uint(!up && jump > .25));
	giFlickerAdd(counters, b + GI_FLICKER_DOWN50, uint(!up && jump > .5));
	giFlickerAdd(counters, b + GI_FLICKER_DOWN100, uint(!up && jump > 1));
	giFlickerAdd(counters, b + GI_FLICKER_UP_ENERGY, up && jump > .25 ? delta : 0.);
	giFlickerAdd(counters, b + GI_FLICKER_DOWN_ENERGY, !up && jump > .25 ? -delta : 0.);
	// Non-negative floats order as their bit patterns.
	uint largest = simd_max(as_type<uint>(jump));
	if (simd_is_first() && largest) atomic_fetch_max_explicit(&counters[b + GI_FLICKER_MAX_JUMP], largest, memory_order_relaxed);
	if (m.outliers) {
		float smooth = valid ? giFlickerLuma(filtered.read(xy)) : 0, scale = max(smooth, m.floorLevel);
		bool out8 = valid && L > 8 * scale, out32 = valid && L > 32 * scale;
		giFlickerAdd(counters, b + GI_FLICKER_OUT8, uint(out8));
		giFlickerAdd(counters, b + GI_FLICKER_OUT32, uint(out32));
		giFlickerAdd(counters, b + GI_FLICKER_OUT8_ENERGY, out8 ? L : 0.);
		giFlickerAdd(counters, b + GI_FLICKER_OUT32_ENERGY, out32 ? L : 0.);
	}
	if (inside)
		after.write(float4(valid ? L : -1, valid ? (compared ? mix(h.y, L, m.rate) : L) : 0, 0, 0), xy);
}
