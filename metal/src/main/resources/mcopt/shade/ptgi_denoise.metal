// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// Temporal variance-guided filtering of demodulated diffuse radiance. History remains
// in linear light. Log luminance is used only to estimate the spatial filter's weights.
static float giFilterLogLight(float3 rgb) {
	return log2(1 + 16 * dot(rgb, float3(.2126, .7152, .0722)));
}
static uint giFilterSurface(float4 n, float depth) {
	float2 oct = n.xy / max(abs(n.x) + abs(n.y) + abs(n.z), 1e-8);
	if (n.z < 0) oct = (1 - abs(oct.yx)) * select(float2(-1), float2(1), oct >= 0);
	uint2 code = uint2(round(saturate(oct * .5 + .5) * 127));
	// Positive reverse-Z depth leaves its half sign bit available as a validity
	// bit. The class occupies two independent bits, including crossed plants (3).
	return (uint(as_type<ushort>(half(depth))) & 0x7fffu) | 0x8000u | (code.x << 16) | (code.y << 23) |
		   (uint(n.w) << 30);
}
static bool giFilterAccept(uint history, float4 n, float z) {
	if (!(history & 0x8000u) || (history >> 30) != uint(n.w))
		return false;
	float storedZ = float(as_type<half>(ushort(history & 0x7fffu)));
	if (abs(z - storedZ) > max(1e-6, abs(z) * .012)) return false;
	float2 oct = float2((history >> 16) & 127, (history >> 23) & 127) * (2. / 127.) - 1.;
	float3 old = float3(oct, 1 - abs(oct.x) - abs(oct.y));
	old.xy += select(float2(1), float2(-1), old.xy >= 0) * saturate(-old.z);
	return dot(n.xyz, normalize(old)) > .93;
}
// The near terrain's cardinal plane is in world space modulo 256 blocks.
// This exceeds the 96-block scene and preserves sub-block precision on long trips.
// Bound the separation along a grazing face as well as the gap between planes.
static bool giModelFaceKey(uint guide) { return (guide >> 28) == 0xdu; }
static bool giPartialSurface(uint guide) { return (guide >> 28) == 0xeu || giModelFaceKey(guide); }
static float giFilterFaceDistance(uint2 prior, uint key, float plane, float expectedZ, float distance) {
	float gap = abs(as_type<float>(prior.y & ~1u) - plane);
	if (giPartialSurface(prior.y) || !(prior.x & 0x8000u) || !(prior.y & 1u) || (prior.x >> 16) != (key >> 16) ||
	    min(gap, abs(256. - gap)) >= .015) return 1e20;
	float storedZ = float(as_type<half>(ushort(prior.x & 0x7fffu)));
	return abs(storedZ - expectedZ) * distance / max(max(storedZ, expectedZ), 1e-6);
}
// A partial block may have disconnected strips on the same cardinal plane.
// Full blocks store a finite signed plane within the near volume. The high
// nibble below is outside that range and leaves regular guide bits untouched.
static bool giPartialPower(half power) { return (as_type<ushort>(power) & 0x8000u) != 0 || power > 1.h; }
static uint giPartialKey(float3 local, float3 position, float3 normal, half power, device const uint *cellStorage,
                         constant GiPixelParams &p, bool hasCells) {
	uint bits = as_type<ushort>(power), face = ~0u;
	if (bits > 0xbc00u) face = bits - 0xbc01u;
	else if (power > 1.h && hasCells) {
		int3 at = int3(floor(position - p.grid.xyz - .003 * normal));
		if (all(at >= 0) && all(at < int(p.grid.w))) {
			GiGrid cells = giGrid(cellStorage);
			device const GiCell &cell = cells[giIndex(uint3(at), uint(p.grid.w))];
			uint ordinal = bits - 0x3c01u;
			if (cell.albedo.w == 2 && cell.sky.z < 0 && ordinal < uint(cell.sky.w)) face = uint(-cell.sky.z-1) + ordinal;
		}
	}
	if (face <= 65535u) {
		uint3 voxel = uint3(int3(floor(local - .003 * normal))) & 7u;
		return 0xd0000001u | (face << 1) | (voxel.x << 17) | (voxel.y << 20) | (voxel.z << 23);
	}
	uint3 point = uint3(round(fract(local * .25) * 256.)) & 255u;
	float3 along = abs(position) * (1. - abs(normal));
	uint transverse = along.x >= max(along.y,along.z) ? 0u : along.y >= along.z ? 1u : 2u;
	return 0xe0000001u | (point.x << 4) | (point.y << 12) | (point.z << 20) | (transverse << 2);
}
static uint giCardinalAxis(uint key) {
	uint2 oct = uint2(key >> 16, key >> 23) & 127u;
	return oct.y == 64u && oct.x != 64u ? 0u : oct.x == 64u && oct.y != 64u ? 1u : 2u;
}
static bool giPartialSupport(uint a, uint b, uint normalAxis) {
	if (giModelFaceKey(a) || giModelFaceKey(b)) return a == b;
	uint3 qa = (uint3(a) >> uint3(4,12,20)) & 255u, qb = (uint3(b) >> uint3(4,12,20)) & 255u;
	uint3 gap = max(qa,qb)-min(qa,qb);
	gap = min(gap, 256u-gap);
	return gap[normalAxis] < 2u && max(gap.x,max(gap.y,gap.z)) < 32u &&
	       gap[(a >> 2) & 3u] <= 8u && gap[(b >> 2) & 3u] <= 8u;
}
// The steady history limit is set for light that follows the sky and sun. A still texel lit mostly by placed
// lights keeps a longer history: the limit is divided by its daylight share, never by less than this floor.
constant float GI_STEADY_SHARE_FLOOR = .0625;
// The share is taken this much larger than its estimate, which trails a rising sky and whose noise, through the
// history length it sets, darkens a rising texel a little. Above 1/margin a texel keeps the global limit exactly.
constant float GI_STEADY_SHARE_MARGIN = 1.25;
// The daylight mean behind that share forgets at least this fast, so light that newly reaches a texel (a sunlit
// patch moving onto it) shortens its history within about this many frames.
constant float GI_DAYLIGHT_RATE = 1. / 64.;
// Daylight luminance of a traced texel: its alpha is 1 + the share of its light that is not daylight (gi_pixel_trace).
static float giDaylight(float4 sample, float3 albedo, float luminance) {
	float3 light = giIncidentLight(sample.rgb, albedo);
	return min(saturate(2. - sample.a) * dot(light, float3(.2126, .7152, .0722)), luminance);
}
static float3 giFilterPosition(uint2 xy, float z, constant GiPixelParams &p, float surfaceClass = 0.) {
	float2 src = giObservedRaster(xy, surfaceClass, p);
	return giUnproject(src, z, p);
}
// A geometry edit (a door, trapdoor or fence gate turning, a block placed or broken) changes the light of receivers that
// see the changed cells: their direct light may pass through them and their first bounce may land on them. Those keep a
// history of at most GI_EDIT_HISTORY frames while the edit is marked (24 frames, mcgipixel.m). With 6 the light that
// changed reaches 90% of its new level in 16 to 19 frames (GI_DOOR_EDITS over 6 seeds; a 6-frame history alone takes 13,
// and the mark fades back to the full history from frame 16 on; 8 and 12 take about twice and three times as long), and
// the history is barely noisier than with 8 or 12. Receivers that see
// none of the changed cells keep their own history: light that reaches them only over two bounces through the cells
// follows within their ordinary history. A receiver whose sampled direct light crosses the changed cells, or that lies
// on them, restarts in gi_pixel_trace on the publication frame (GiShadowEdit). Sight is walked through the cells (3D DDA, Amanatides & Woo 1987): only full opaque blocks stop it, so slabs,
// panes and the edited shapes themselves count as seen through. Two lines are tried, to the nearest point of the changed
// cells and to their middle.
constant float GI_EDIT_HISTORY = 6.;
static bool giEditSight(float3 from, float3 to, float3 low, float3 high, GiGrid cells, int side) {
	float3 d = to - from;
	int3 cell = int3(floor(from)), step = int3(sign(d));
	float3 inverse = 1. / max(abs(d), float3(1e-6));
	float3 next = select(from - floor(from), floor(from) + 1. - from, d > 0) * inverse;
	for (uint k = 0; k < 64; k++) {
		if (all(float3(cell) >= low) && all(float3(cell) < high)) return true;
		if (k > 0 && all(cell >= 0) && all(cell < side) && cells[giIndex(uint3(cell), uint(side))].albedo.w == 1) return false;
		float t = min(next.x, min(next.y, next.z));
		if (t >= 1.) return true;
		if (next.x == t) { cell.x += step.x; next.x += inverse.x; }
		else if (next.y == t) { cell.y += step.y; next.y += inverse.y; }
		else { cell.z += step.z; next.z += inverse.z; }
	}
	return true;
}
static float giEditStrength(float3 local, float3 normal, constant GiChangedRegion *edits, device const uint *cellStorage, int side) {
	GiGrid cells = giGrid(cellStorage);
	float3 from = local + .02 * normal;
	float strength = 0;
	for (uint i = 0; i < 4; i++) {
		constant GiChangedRegion &edit = edits[i];
		if (edit.minimum.w <= 0) continue;
		float distance = length(max(max(edit.minimum.xyz - local, local - edit.maximum.xyz), 0.));
		float near = edit.minimum.w * (1. - smoothstep(4., 12., distance));
		if (near <= strength) continue;
		if (giEditSight(from, clamp(from, edit.minimum.xyz, edit.maximum.xyz), edit.minimum.xyz, edit.maximum.xyz, cells, side) ||
		    giEditSight(from, .5 * (edit.minimum.xyz + edit.maximum.xyz), edit.minimum.xyz, edit.maximum.xyz, cells, side))
			strength = near;
	}
	return strength;
}
kernel void gi_filter_temporal(
    constant GiPixelParams &p [[buffer(0)]], constant uint &reset [[buffer(1)]], constant float2 &jitterMotion [[buffer(2)]], constant uint &alternateMode [[buffer(7)]],
    constant uint &separateHand [[buffer(4)]], constant float &steadyLimit [[buffer(6)]],
    constant float4 &planeOrigin [[buffer(3)]], device const uint *cellStorage [[buffer(5)]], constant GiChangedRegion *edits [[buffer(8)]],
    texture2d<half, access::read> raw [[texture(0)]], texture2d<half, access::read> albedo [[texture(1)]],
    texture2d<half, access::read> normals [[texture(2)]], texture2d<float, access::read> depths [[texture(3)]],
    texture2d<half, access::read> motion [[texture(4)]], texture2d<half, access::read> reactive [[texture(5)]],
    texture2d<half, access::read> oldColor [[texture(6)]], texture2d<half, access::read> oldMoments [[texture(7)]],
    texture2d<uint, access::read> oldSurface [[texture(8)]], texture2d<half, access::write> color [[texture(9)]],
    texture2d<half, access::write> moments [[texture(10)]], texture2d<uint, access::write> surface [[texture(11)]],
    texture2d<half, access::read> handDirect [[texture(12)]], texture2d<uint, access::read_write> alternate [[texture(13)]],
    uint2 xy [[thread_position_in_grid]]) {
	uint2 size = uint2(p.screen.zw);
	if (any(xy >= size)) return;
	float4 sample = float4(raw.read(xy));
	if (sample.a < .5) {
		if (alternateMode) alternate.write(uint4(0), xy);
		color.write(half4(0), xy);
		moments.write(half4(0), xy);
		surface.write(uint4(0), xy);
		return;
	}
	float4 n = float4(normals.read(xy));
	float z = depths.read(xy).x;
	half4 sourceMaterial = albedo.read(xy);
	float4 material = float4(sourceMaterial);
	float3 incident = sample.rgb;
	if (separateHand) incident = max(0., incident - float3(handDirect.read(xy).rgb));
	float3 estimate = giIncidentLight(incident, material.rgb);
	float3 historyColor = 0;
	float historySecond = 0, historyFast = 0; // zero: no fast mean stored
	float luminance = dot(estimate, float3(.2126, .7152, .0722));
	float second = luminance * luminance;
	float daylight = giDaylight(sample, material.rgb, luminance), historyDaylight = 0;
	float count = 1;
	float3 position = giFilterPosition(xy, z, p, n.w);
	float2 rayShift = float2(giRasterOffset(n.w)) * p.screen.zw / p.screen.xy;
	n.w = giReceiverClass(n.w);
	float2 velocity = float2(motion.read(xy).xy);
	float2 displacement = abs(velocity - jitterMotion);
	float travel = max(displacement.x, displacement.y);
	// Successive jittered samples of a stationary texel belong to the same
	// footprint. Repeated bilinear reprojection would diffuse its lighting edges.
	float stationary = 1 - smoothstep(.025, .25, travel);
	// RG16F motion at this tolerance drifts less than a tenth of a trace texel
	// even over a fully settled 320-frame history.
	bool singleTap = travel < 1. / 4096.;
	float2 q = singleTap ? float2(xy) : float2(xy) + velocity - stationary * jitterMotion;
	q += (1. - stationary) * rayShift;
	float reactivity = float(reactive.read(xy).x);
	uint surfaceKey = giFilterSurface(n, z);
	// Packed octahedral normals can map a tilted model and a cardinal block
	// face to the same code. A low mantissa bit distinguishes the two guides.
	bool blockFace = n.w == 0 && all(n.xyz == round(n.xyz)) && dot(n.xyz, n.xyz) == 1.;
	float plane = dot(n.xyz, blockFace ? position - planeOrigin.xyz : position);
	float cameraDistance = length(position);
	bool partial = blockFace && giPartialPower(sourceMaterial.a);
	uint coord = partial ? giPartialKey(position-planeOrigin.xyz,position,n.xyz,sourceMaterial.a,cellStorage,p,planeOrigin.w != 0) : (as_type<uint>(plane) & ~1u) | uint(blockFace);
	bool planeHistory = blockFace && reactivity < .125;
	// Jitter can alternate two different rectangles. Preserve the displaced
	// observation briefly, with its own light, variance, depth and sample count.
	uint4 recalled = 0, keep = 0;
	if (alternateMode == 2u && travel < 1./512. && reactivity == 0) {
		recalled = alternate.read(xy);
		if (((p.control.z - (recalled.z >> 24)) & 255u) > 4u) recalled = 0;
		keep = recalled;
		uint2 displaced = oldSurface.read(xy).xy;
		if (displaced.y != coord && giModelFaceKey(displaced.y) && (displaced.x & 0x8000u)) {
			half4 value = oldColor.read(xy);
			half moment = oldMoments.read(xy).x;
			uint age = uint(clamp(value.a, 0.h, 511.h));
			keep = uint4(as_type<uint>(value.rg), as_type<uint>(half2(value.b, moment)),
			             ((p.control.z - 1u) << 24) | (age << 15) | (displaced.x & 0x7fffu), displaced.y);
		}
	}
	if (alternateMode) alternate.write(keep, xy);
	if (!reset && reactivity < .999 && all(q > -1) && all(q < float2(size))) {
		float3 pos = position;
		if (n.w == 1 && p.movers.y) pos -= giEntityTranslation(pos, p);
		float4 old = p.prevViewProj * float4(pos, 1);
		float2 f = fract(q);
		int2 first = int2(floor(q));
		float4 previous = 0;
		float previousSecond = 0, previousFast = 0, fastWeight = 0, previousDaylight = 0;
		float total = 0;
		bool daylightKnown = true;
		for (int i = 0; i < (singleTap ? 1 : 4); i++) {
			int2 tap = first + int2(i & 1, i >> 1);
			if (any(tap < 0) || any(tap >= int2(size)) || old.w <= 0) continue;
			uint2 uv = uint2(tap);
			uint2 prior = oldSurface.read(uv).xy;
			if (giPartialSurface(prior.y) != partial) continue;
			if (partial) {
				if ((prior.x & 0x8000u) == 0u || (prior.x >> 16) != (surfaceKey >> 16) || !giPartialSupport(coord,prior.y,giCardinalAxis(surfaceKey))) continue;
				float stored = float(as_type<half>(ushort(prior.x & 0x7fffu)));
				float expected = old.z/old.w;
				if (abs(stored-expected)*cameraDistance > (giModelFaceKey(coord) ? 1.5 : .5)*max(max(stored,expected),1e-6)) continue;
			} else if (planeHistory) {
				if (giFilterFaceDistance(prior, surfaceKey, plane, old.z / old.w, cameraDistance) > .5) continue;
			} else if (bool(prior.y & 1u) != blockFace || !giFilterAccept(prior.x, n, old.z / old.w)) continue;
			float w = ((i & 1) ? f.x : 1 - f.x) * ((i & 2) ? f.y : 1 - f.y);
			previous += w * float4(oldColor.read(uv));
			half4 stored = oldMoments.read(uv);
			previousSecond += w * ((exp2(float(stored.x)) - 1) / 256);
			previousFast += w * float(stored.z);
			fastWeight += stored.z > 0 ? w : 0;
			previousDaylight += w * float(stored.w);
			total += w;
		}
		// Prefer the exact observation from this texel before borrowing a neighbor.
		if (total <= .01 && giModelFaceKey(coord) && recalled.w == coord && old.w > 0) {
			float previousZ = float(as_type<half>(ushort(recalled.z & 0x7fffu)));
			float expected = old.z / old.w;
			if (abs(previousZ - expected) * cameraDistance <= .5 * max(max(previousZ,expected),1e-6)) {
				half2 bm = as_type<half2>(recalled.y);
				previous = float4(float2(as_type<half2>(recalled.x)), float(bm.x), float((recalled.z >> 15) & 511u));
				previousSecond = (exp2(float(bm.y)) - 1) / 256;
				// The recalled observation keeps no daylight mean: take all of its light as daylight.
				daylightKnown = false;
				total = 1;
			}
		}
		// Jitter can put a different surface on the previous texel. Use the
		// nearest previous observation of the same face if one is close enough.
		if (total <= .01 && planeHistory && (!partial || giModelFaceKey(coord)) && old.w > 0) {
			float2 target = float2(xy) + velocity + rayShift;
			int2 center = int2(round(target));
			float best = 1e20;
			uint2 bestUV = size;
			for (int y = -1; y <= 1; y++) for (int x = -1; x <= 1; x++) {
				int2 tap = center + int2(x, y);
				if (any(tap < 0) || any(tap >= int2(size))) continue;
				uint2 uv = uint2(tap);
				uint2 prior = oldSurface.read(uv).xy;
				float dz;
				if (giModelFaceKey(coord)) {
					if (prior.y != coord || !(prior.x & 0x8000u) || (prior.x >> 16) != (surfaceKey >> 16)) continue;
					float stored = float(as_type<half>(ushort(prior.x & 0x7fffu)));
					float expected = old.z/old.w;
					dz = abs(stored - expected)*cameraDistance/max(max(stored,expected),1e-6);
				} else dz = giFilterFaceDistance(prior, surfaceKey, plane, old.z / old.w, cameraDistance);
				if (dz > .5) continue;
				float2 delta = float2(tap) - target;
				float score = dot(delta, delta) + 4 * dz * dz;
				if (score < best) { best = score; bestUV = uv; }
			}
			if (bestUV.x < size.x) {
				previous = float4(oldColor.read(bestUV));
				previous.w = min(previous.w, 24.);
				half4 stored = oldMoments.read(bestUV);
				previousSecond = (exp2(float(stored.x)) - 1) / 256;
				previousFast = float(stored.z);
				fastWeight = float(stored.z > 0);
				previousDaylight = float(stored.w);
				total = 1;
			}
		}
		if (total > .01) {
			// A moving grazing face can be thinner than the ray footprint.
			// Retain more observations there once the physical plane is confirmed.
			float incidence = abs(dot(n.xyz, position)) / max(cameraDistance, .001);
			float grazing = planeHistory ? 1. - smoothstep(.08, .25, incidence) : 0.;
			historyColor = previous.rgb / total;
			float historyMean = dot(historyColor, float3(.2126, .7152, .0722));
			historyDaylight = daylightKnown ? previousDaylight / total : historyMean;
			// The global steady limit bounds the lag of light that follows the sky and sun. Light from placed
			// lights does not change with them, so a texel's own limit is the global one over its daylight share.
			// A steady sky (320) or a share of 1 leaves the limit as it was; GI_STEADY_GLOBAL keeps it for comparison.
			float steady = steadyLimit;
			if (steadyLimit < 320. && !(p.control.x & GI_STEADY_GLOBAL)) {
				float share = saturate(GI_STEADY_SHARE_MARGIN * (historyDaylight + 1e-6) / (historyMean + 1e-6));
				steady = min(320., steadyLimit / max(share, GI_STEADY_SHARE_FLOOR));
			}
			float settled = planeHistory && travel < 1./512. && reactivity == 0 ? steady : 80.;
			float historyLimit = mix(settled, mix(32., 64., grazing), smoothstep(.03, .5, travel));
			float powerChange = saturate(1 - abs(material.a));
			float powerLimit = 1. / clamp(2. * sqrt(powerChange), 1. / historyLimit, 1.);
			float evidence = previous.w;
			if (planeHistory && total < .999) {
				// A thin moving face can cover only a fraction of the bilinear
				// footprint even when its accepted samples are fully converged.
				evidence = min(previous.w / total, mix(mix(16., 32., grazing), historyLimit, total));
			}
			count = min(1 + evidence, min(mix(historyLimit, 2., reactivity), powerLimit));
			if (edits[0].minimum.w > 0) {
				float edited = giEditStrength(position - p.grid.xyz, n.xyz, edits, cellStorage, int(p.grid.w));
				if (edited > 0) count = min(count, mix(historyLimit, GI_EDIT_HISTORY, edited));
			}
			historySecond = previousSecond / total;
			historyFast = fastWeight > 0 ? previousFast / fastWeight : 0;
		}
	}
	// GI_TRY_FILTER keeps a second, four-frame mean of this texel's fresh rays beside its
	// history. Both estimate the same light, whatever the noise looks like, so they part only
	// when the light changes: a lamp moved, dimmed or went away. The history then restarts
	// short enough to follow, and the spatial seed below fills its first frames.
	bool tryFilter = (p.control.x & GI_TRY_FILTER) != 0;
	float historyMean = dot(historyColor, float3(.2126, .7152, .0722)), fast = 0, change = 0, drift = 0;
	// Both tests below also pass by chance: one bright path lifts the fast mean of a settled texel well past
	// three spreads, and on about one such texel in a hundred the 3x3 vote agrees by luck, which in a held
	// view is about ten restarts a frame at 480x300, each of which then shows its bright path at half weight.
	// The luck does not repeat, a real change does: restart only when both passed the frame before too.
	// The previous verdict is the low bit of the stored fast mean, a 2^-11 nudge to that mean.
	bool parted = false, partedBefore = false;
	if (tryFilter) {
		float rate = max(1. / count, .25);
		fast = mix(historyFast > 0 ? historyFast : historyMean, luminance, rate);
		// The fast mean's own spread follows from the history's per-ray spread.
		float spread = sqrt(max(historySecond - historyMean * historyMean, 0.) * rate / (2. - rate));
		drift = count > 4. ? (fast - historyMean) / max(spread, .02 * historyMean + 1e-7) : 0.;
		change = abs(fast - historyMean) / max(max(fast, historyMean), 1e-7);
		int2 nearest = int2(floor(q + .5));
		if (abs(drift) > 3. && all(nearest >= 0) && all(nearest < int2(size)))
			partedBefore = (as_type<ushort>(oldMoments.read(uint2(nearest)).z) & 1u) != 0;
	}
	// During the first eight samples, seed the estimate and its variance with
	// fresh rays from the same physical surface. Albedo stays at raster resolution.
	if (count <= 8. || abs(drift) > 3.) {
		float3 sum = 4 * estimate;
		float sumSecond = 4 * second, sumDaylight = 4 * daylight;
		float weight = 4, votes = 1, above = 0, below = 0;
		for (int y = -1; y <= 1; y++) for (int x = -1; x <= 1; x++) {
			if (!(x || y)) continue;
			int2 tap = int2(xy) + int2(x, y);
			if (any(tap < 0) || any(tap >= int2(size))) continue;
			uint2 uv = uint2(tap);
			float4 neighbor = float4(raw.read(uv));
			float4 normal = float4(normals.read(uv));
			if (neighbor.a < .5 || giReceiverClass(normal.w) != n.w || dot(n.xyz, normal.xyz) < .94) continue;
			float3 delta = giFilterPosition(uv, depths.read(uv).x, p, normal.w) - position;
			half4 tapMaterial = albedo.read(uv);
			if (giPartialPower(tapMaterial.a) != partial) continue;
			if (partial && (dot(delta,delta) > 2.25 || !giPartialSupport(coord,giPartialKey(position+delta-planeOrigin.xyz,position+delta,normal.xyz,tapMaterial.a,cellStorage,p,planeOrigin.w != 0), giCardinalAxis(surfaceKey)))) continue;
			float plane = max(abs(dot(delta, normal.xyz)), abs(dot(delta, n.xyz)));
			float w = (x && y ? 1. : 2.) * (1 - smoothstep(.015, .06, plane));
			float3 incoming = neighbor.rgb;
			if (separateHand) incoming = max(0., incoming - float3(handDirect.read(uv).rgb));
			float3 irradiance = giIncidentLight(incoming, float3(tapMaterial.rgb));
			float luma = dot(irradiance, float3(.2126, .7152, .0722));
			sum += w * irradiance;
			sumSecond += w * luma * luma;
			sumDaylight += w * giDaylight(neighbor, float3(tapMaterial.rgb), luma);
			weight += w;
			if (w > 0) { votes++; above += float(luma > historyMean); below += float(luma < historyMean); }
		}
		// A run of unlucky frames can move the fast mean too. A real change also moves
		// most of the fresh rays around the texel to the same side of its history.
		parted = abs(drift) > 3. && 3. * (drift > 0. ? above : below) > 2. * votes;
		if (parted && partedBefore) count = max(min(count, .25 / change), 2.);
		if (count <= 8.) {
			estimate = sum / weight;
			second = sumSecond / weight;
			daylight = sumDaylight / weight;
		}
	}
	if (tryFilter) fast = float(as_type<half>(ushort((as_type<ushort>(half(min(fast, 60000.))) & ~1u) | uint(parted))));
	estimate = mix(historyColor, estimate, 1 / count);
	second = mix(historySecond, second, 1 / count);
	daylight = mix(historyDaylight, daylight, max(1 / count, GI_DAYLIGHT_RATE));
	color.write(half4(half3(min(estimate, 60000.)), half(count)), xy);
	// The linear second moment measures intermittent bright paths. Its logarithmic
	// storage fits the full half-float radiance range without squaring into infinity.
	float mean = dot(estimate, float3(.2126, .7152, .0722));
	float error = sqrt(max(second - mean*mean, 0.) / max(1., count-1));
	float sigma = count < 4 ? 64. : .035 + 8. * log2(1 + 16*error/(1 + 16*mean));
	moments.write(half4(half(log2(1 + 256*second)), half(sigma), half(min(fast, 60000.)), half(min(daylight, 60000.))), xy);
	surface.write(uint4(surfaceKey, coord, 0, 0), xy);
}
// Terrain and model surfaces have different geometric tests. Specialize the traversal
// so a block face can reject its neighbor from the packed guide before fetching color.
template <bool Terrain>
static float3 giFilterGather(
    uint2 xy, uint2 size, uint step, uint2 packed, float4 n, float3 pos, float sigma, float4 center,
    constant GiPixelParams &p, texture2d<half, access::read> input, texture2d<uint, access::read> guides,
    texture2d<half, access::read> moments, texture2d<half, access::read> normals, texture2d<float, access::read> depths) {
	float logCenter = giFilterLogLight(center.rgb);
	float3 centerChroma = center.rgb / (.0625 + max3(center.r, center.g, center.b));
	float3 radiance = center.rgb;
	float2 tangentWeights = 0;
	if (Terrain && (packed.y & 1u)) {
		// A grazing face has a narrow projected footprint. Exchange more light
		// along its visible edge. Both ends of a pair use the same screen-space
		// tangent, and the total weight of the eight directions stays constant.
		uint axis = giCardinalAxis(packed.x);
		float3 face = p.view[axis].xyz;
		float grazing = 1 - smoothstep(.06, .35, abs(face.z));
		tangentWeights = float2(face.y * face.y - face.x * face.x, -2 * face.x * face.y) *
		                 (grazing / max(dot(face.xy, face.xy), .001));
	}
	for (int y = -1; y <= 1; y++) for (int x = -1; x <= 1; x++) {
		if (!(x || y)) continue;
		int2 tap = int2(xy) + int2(x,y) * int(step);
		if (any(tap < 0) || any(tap >= int2(size))) continue;
		uint2 uv = uint2(tap);
		float4 other = 0;
		float plane;
		if (Terrain) {
			uint2 g = guides.read(uv).xy;
			// The temporal pass sets this bit together with a valid color. Each spatial pass preserves validity.
			if (!(g.x & 0x8000u) || (g.x >> 16) != (packed.x >> 16) || ((g.y ^ packed.y) & 1u) || giPartialSurface(g.y) != giPartialSurface(packed.y)) continue;
			if (giPartialSurface(packed.y)) {
				if (!giPartialSupport(packed.y,g.y,giCardinalAxis(packed.x))) continue;
				float zOther = float(as_type<half>(ushort(g.x & 0x7fffu)));
				float3 otherPosition = giFilterPosition(uv, zOther, p, float(normals.read(uv).w));
				float3 d = otherPosition - pos;
				if (dot(d,d) > (giModelFaceKey(packed.y) ? 2.25 : .36)) continue;
				plane = 0.;
			} else plane = abs(as_type<float>(g.y & ~1u) - as_type<float>(packed.y & ~1u));
		} else {
			other = float4(input.read(uv));
			if (other.a < .5) continue;
			float4 normal = float4(normals.read(uv));
			if (giReceiverClass(normal.w) != n.w || dot(n.xyz, normal.xyz) < .94) continue;
			float3 delta = giFilterPosition(uv, depths.read(uv).x, p, normal.w) - pos;
			plane = max(abs(dot(delta, n.xyz)), abs(dot(delta, normal.xyz)));
		}
		if (plane >= .06) continue;
		if (Terrain) other = float4(input.read(uv));
		float w = (x && y ? 1. : 2.) * (1 - smoothstep(.015, .06, plane));
		// Use the same conductance in both directions. A dark pixel with no
		// observed bright paths must still receive energy from its bright neighbor.
		float otherSigma = step == 1 ? float(moments.read(uv).y) : other.a - 1;
		// Differently colored lights can have the same luminance. The offset
		// suppresses hue differences in dark, noisy irradiance estimates.
		float3 chroma = other.rgb / (.0625 + max3(other.r, other.g, other.b));
		float3 difference = abs(chroma - centerChroma);
		float edge = max(abs(giFilterLogLight(other.rgb) - logCenter), 2. * max3(difference.r, difference.g, difference.b));
		w *= exp2(-edge / max(sigma, otherSigma));
		if (Terrain) w *= 1 + (x && y ? float(x * y) * tangentWeights.y : x ? tangentWeights.x : -tangentWeights.x);
		radiance += (other.rgb - center.rgb) * (w / 16);
	}
	return radiance;
}
kernel void gi_filter_spatial(
    constant GiPixelParams &p [[buffer(0)]], constant uint &step [[buffer(1)]], constant uint &separateHand [[buffer(4)]],
    texture2d<half, access::read> input [[texture(0)]], texture2d<uint, access::read> guides [[texture(1)]],
    texture2d<half, access::read> moments [[texture(2)]], texture2d<half, access::read> normals [[texture(3)]],
    texture2d<float, access::read> depths [[texture(4)]], texture2d<half, access::read> albedo [[texture(5)]],
    texture2d<half, access::write> result [[texture(6)]], texture2d<half, access::read> handDirect [[texture(7)]], uint2 xy [[thread_position_in_grid]]) {
	uint2 size = uint2(p.screen.zw);
	if (any(xy >= size)) return;
	float4 center = float4(input.read(xy));
	if (center.a < .5) {
		result.write(half4(0), xy);
		return;
	}
	uint2 packed = guides.read(xy).xy;
	// Near and distant block faces have axis-aligned normals. Their plane
	// separation is the difference of their cached world-space coordinates.
	bool terrain = (packed.x & (1u << 30)) == 0;
	float4 n = 0;
	float3 pos = 0;
	if (terrain && giPartialSurface(packed.y)) {
		float zCenter = float(as_type<half>(ushort(packed.x & 0x7fffu)));
		pos = giFilterPosition(xy, zCenter, p, float(normals.read(xy).w));
	}
	if (!terrain) {
		n = float4(normals.read(xy));
		pos = giFilterPosition(xy, depths.read(xy).x, p, n.w);
		n.w = giReceiverClass(n.w);
	}
	float sigma = step == 1 ? float(moments.read(xy).y) : center.a - 1;
	float3 radiance = terrain
	    ? giFilterGather<true>(xy, size, step, packed, n, pos, sigma, center, p, input, guides, moments, normals, depths)
	    : giFilterGather<false>(xy, size, step, packed, n, pos, sigma, center, p, input, guides, moments, normals, depths);
	if (step == 4) {
		radiance *= float3(albedo.read(xy).rgb);
		if (separateHand) radiance += float3(handDirect.read(xy).rgb);
	}
	result.write(half4(half3(clamp(radiance, 0., 60000.)), step == 4 ? 1 : half(1 + sigma)), xy);
}
