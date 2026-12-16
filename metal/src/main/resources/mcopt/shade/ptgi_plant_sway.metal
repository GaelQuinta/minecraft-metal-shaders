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
									 constant ShadeSway &sw, float shorten = 0.0) {
	float3 d = 0;
	// rooted plants: weight by height (the opposite corner is the quad's other end), 0..1 over a double plant's two halves
	float dy = p.y - opposite.y;
	// (1.2.7, audit D9) a plant that doesn't stand on a block's floor stays still: a flower or a sapling in a pot (4/16 up), which
	// the wind tilted through the rim and passers-by bent out of the pot. Ground plants start at 0, crops on farmland at 15/16.
	// (1.2.8, issue #61) "some short grass never moves, always the same ones": short grass and ferns are drawn up to 0.2 of a block
	// lower by their position (vanilla's XYZ offset), so their feet sit at 0.8..1 of the block below, and from 0.8 to 0.9 this test
	// took them for raised plants: about half of them stood still and ignored passers-by. Only a tall quad counts as raised now,
	// and only up to 0.78.
	// (issue #76) custom 3D plant/flower/sapling models:
	// 1. Only single plants (k == 2) can sit in a flower pot (vanilla flower_pot_cross: y = 4/16..16/16, base = 0.25, |dy| = 0.75);
	//    don't freeze double plants (large_fern) or tall 3D stems/leaves starting > 1px off the floor.
	// 2. Only shift floorY up to floor(yq) + 1 when a quad starts near the top of block floor(yq) (vanilla OffsetType.XYZ downward
	//    shift or crop on farmland) AND crosses into the block above (yhi > floor(yq) + 1); small 3D quads sitting in the top 22%
	//    of their own block (y = 0.78..1.0) stay anchored to floor(yq) instead of getting h = 0.
	// 3. Only full-height crosses (|dy| >= 0.95) snap to 0/1; 3D pieces use continuous p.y - floorY so stems join canopies seamlessly.
	float yq = min(p.y, opposite.y), yhi = max(p.y, opposite.y), base = fract(yq);
	if (k == 2 && abs(base - 0.25) < 0.04 && abs(abs(dy) - 0.75) < 0.04)
		return float3(0);
	float blockFloor = yq - base;
	float floorY = blockFloor + (base >= 0.78 && yhi > blockFloor + 1.001 ? 1.0 : 0.0);
	float h = abs(dy) >= 0.95 ? (dy > 0.0 ? 1.0 : 0.0) : saturate(p.y - floorY);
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
	// Only the terrain shader's shadow caster passes shorten > 0 (grass seen at a grazing angle by the sun); the traced
	// geometry follows the drawn plant, so its callers pass none. Kept so that this stays his sway, statement for statement.
	if (shorten > 0.0) {
		float root = (abs(dy) >= 0.95 ? yq : floorY) - (k == 4 ? 1.0 : 0.0);
		d.y -= shorten * (p.y + d.y - root);
	}
	return d;
}
