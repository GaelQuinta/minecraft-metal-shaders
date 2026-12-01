// Copyright 2026 mcopt-shade contributors. Apache-2.0.
struct ShadeSway {
	float4 phase;	 // the wobble terms' time phases (radians)
	float4 wind;	 // x, z the wind's direction (unit), y its strength (weather included), w the gusts' time phase
	float4 amp;		 // amplitudes in blocks: x leaves, y plants, z vines, w crops (all 0: off)
	float4 info;	 // x, y the class map's size in texels, z pushers in use (0..8), w push strength (0..1)
	float4 push[8];	 // pushers: camera-relative feet centre xyz, w radius (blocks)
	float4 pushH[2]; // their heights (blocks), four a vector
	float4
		leafPhase; // (1.2.7 candidate 7) the leaves' and vines' own wobble phases (ShadeFoliage: mcopt.shade.foliage.leafSpeed)
};
// Called by both the raster vertex stage and the hardware ray geometry update.
static inline float3 shadeRootedSway(float3 p, float3 opposite, int3 origin, float3 cam, uint k, float gate, float fade,
									 constant ShadeSway &sw) {
	float3 d = 0;
	// rooted plants: weight by height (the opposite corner is the quad's other end), 0..1 over a double plant's two halves
	float dy = p.y - opposite.y;
	// (1.2.7, audit D9) a plant that doesn't stand on a block's floor stays still: a flower or a sapling in a pot (4/16 up), which
	// the wind tilted through the rim and passers-by bent out of the pot. Ground plants start at 0, crops on farmland at 15/16.
	// (1.2.8, issue #61) "some short grass never moves, always the same ones": short grass and ferns are drawn up to 0.2 of a block
	// lower by their position (vanilla's XYZ offset), so their feet sit at 0.8..1 of the block below, and from 0.8 to 0.9 this test
	// took them for raised plants: about half of them stood still and ignored passers-by. Only a tall quad counts as raised now,
	// and only up to 0.78.
	float yq = min(p.y, opposite.y), base = fract(yq);
	bool tall = abs(dy) >= 0.7;
	if (tall && base > 0.06 && base < 0.78)
		return float3(0);
	// (1 at a tall quad's top corners, 0 at its bottom ones. 1.2.8: a model made of smaller pieces, a resource pack's 3D flower or a
	// sunflower's head, by each corner's height over its block's floor, so its pieces move together instead of each shearing alone)
	float h = tall ? (dy > 0.0 ? 1.0 : 0.0) : saturate(p.y - (yq - base + (base >= 0.78 ? 1.0 : 0.0)));
	float hw = k == 3 ? 0.5 * h : k == 4 ? 0.5 + 0.5 * h : h;
	float w = hw * hw;
	if (w <= 0.0)
		return float3(0);
	float amp = (k == 6 ? sw.amp.w : sw.amp.y) * gate;
	if (amp > 0.0) {
		// a lean down the wind that gust fronts sweep across the field (24-block waves travelling down the wind at ~3 blocks/s:
		// whole patches bend together, visible while walking too) and a sway of each plant's own (its column's phase, from its
		// quad's centre: the quads of a block and the two halves of a double plant share it, neighbours sway apart)
		float2 cxz = float2(origin.xz & 1023) + 0.5 * (p.xz + opposite.xz);
		uint2 cc = uint2(int2(floor(cxz)) & 1023);
		uint hh = (cc.x * 73856093u) ^ (cc.y * 19349663u);
		hh = (hh ^ (hh >> 13)) * 1274126177u;
		float ph = float(hh >> 16) * (6.2831853 / 65536.0);
		float2 dir = sw.wind.xz, side = float2(-dir.y, dir.x);
		float front = 0.5 + 0.5 * sin(sw.wind.w - dot(dir, cxz) * (6.2831853 / 24.0));
		float wob = sin(sw.phase.y + ph) + 0.4 * sin(sw.phase.w + 2.0 * ph);
		d.xz = (dir * (0.3 + 0.7 * front * front + 0.3 * wob) + side * 0.3 * sin(sw.phase.x + 1.7 * ph)) * (amp * w);
	}
	// pushed aside by nearby entities (indoors too)
	int n = int(sw.info.z);
	if (n > 0 && sw.info.w > 0.0) {
		float3 c = p + cam;
		for (int i = 0; i < n; i++) {
			float4 e = sw.push[i];
			float eh = sw.pushH[i >> 2][i & 3];
			float3 r = c - e.xyz;
			if (r.y < -0.5 || r.y > eh + 0.25)
				continue;
			float dist = length(r.xz);
			float f = 1.0 - smoothstep(0.1, e.w, dist);
			if (f <= 0.0)
				continue;
			f *= f * (3.0 - 2.0 * f);
			float2 away = dist > 0.001 ? r.xz / dist : sw.wind.xz;
			d.xz += away * (f * 0.55 * sw.info.w * w * fade);
			d.y -= f * 0.25 * sw.info.w * w * fade;
		}
	}
	return d;
}
