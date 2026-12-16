// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// Temporal variance-guided filtering of demodulated diffuse radiance. History remains
// in linear light. Log luminance is used only to estimate the spatial filter's weights.
static float giFilterLogLight(float3 rgb) {
	return log2(1 + 16 * dot(rgb, float3(.2126, .7152, .0722)));
}
// mcopt.shade.ptgi.test.detail (GI_TEST_DETAIL in mcgi.h; giFilterDetail in mcgifilter.h builds the two kernels with this
// constant set). Off, every branch on giDetail below is compiled out and the kernels are the ones without it.
//
// The spatial filter's edge stop works on log2(1 + 16 L) with a tolerance of .035 + 8 log2(1 + 16 e / (1 + 16 L)), e the
// standard error of the texel's mean. In linear light that is exp(-|dL| / (11.5 e + .035 L + .0022)), the same in all
// three steps. Two things in it blur light detail. The absolute .0022 is 40% of a moonlit texel's whole level (about
// .005), so dim light is blurred however long its history. And the 11.5 standard errors stay through the wider steps
// although their input is already smoothed, so a shadow edge several errors high is still spread over all 15 texels.
// With the switch on:
//   - the temporal pass hands the standard error itself to the spatial steps (a young history's error is itself a guess
//     from few rays, so it is taken 1 + GI_DETAIL_YOUNG / n times larger), and each step hands on the error of its own
//     output (its weights, squared, over its inputs' squared errors), so the wider steps compare smoothed values against
//     their own, smaller error;
//   - the tolerance is in standard errors and in the level, GI_DETAIL_SPREADS e + GI_DETAIL_RELATIVE L, with only
//     GI_DETAIL_FLOOR absolute, so light a hundred times dimmer with a hundred times less noise is filtered the same;
//   - from the second step on, a difference well beyond the two texels' errors is a light edge, not noise, and a second
//     factor exp(-dL^2 / (GI_DETAIL_EDGE^2 (e1^2 + e2^2))) closes the filter across it. The first step keeps the plain
//     tolerance: single texels' errors are too poorly known (rare bright paths) to call one of them an edge;
//   - where the error is a large share of the level, the light comes from a few bright paths and the error itself is
//     poorly known: both terms take it 1 + GI_DETAIL_HEAVY e / L times larger. Without this the second factor leaves
//     bright specks beside hidden lamps (GI_SPECK_DETAIL: 4 of 17 scenes failed); with it those scenes have fewer than
//     with the switch off, and a lamp-lit wall whose error is a few percent of its level is barely affected.
//   - the difference that is tested is not the tap's from the centre but the mean of the tap and the tap opposite
//     it from the centre. Across a steady slope of light (the falloff around a lamp) that mean equals the centre,
//     and averaging the two taps with one weight leaves a slope as it is, so there is nothing to stop; across an
//     edge it is half the step. Testing each tap alone closed the filter along every slope: it kept the slope, which
//     the pair keeps anyway, and gave up the averaging, which showed as slow crawl (GI_DETAIL_ONLY: 83% more than
//     with the switch off in the lamp-lit room, for 66% less blur; with the pairs no more crawl than off, for 41%
//     less blur, and in the moonlit yard 8% more for 35% less). A tap without a usable opposite is tested alone.
//     With GI_DETAIL_EDGE at 4 the pairs gave 36% and 32% less blur, at 2 46% and 39% with 17% more crawl in the yard.
// A tap's weight now depends on the tap opposite it, so the two directions between two texels no longer weigh exactly
// the same and a step can gain or lose a little light: the mean moves by under 0.05% (GI_DETAIL_ONLY fails over 1%).
constant bool giDetailSwitch [[function_constant(57)]];
constant bool giDetail = is_function_constant_defined(giDetailSwitch) && giDetailSwitch;
constant float GI_DETAIL_SPREADS = 11.5;
constant float GI_DETAIL_RELATIVE = .035;
constant float GI_DETAIL_FLOOR = 2e-5;
constant float GI_DETAIL_EDGE = 3.;
constant float GI_DETAIL_YOUNG = 16.;
constant float GI_DETAIL_HEAVY = 8.;
// The edge stop between two texels' light, given the standard errors of their luminance.
static float giDetailStop(float3 a, float3 b, float errorA, float errorB, bool edges) {
	const float3 luma = float3(.2126, .7152, .0722);
	float la = dot(a, luma), lb = dot(b, luma), level = max(la, lb), error = max(errorA, errorB);
	float difference = abs(la - lb);
	// An error that is a large share of the level comes from a few bright paths (the share is about one over the root of
	// their number) and is itself that uncertain: such texels get more room.
	float heavy = 1. + GI_DETAIL_HEAVY * min(error / (level + GI_DETAIL_FLOOR), 1.);
	error *= heavy;
	float stop = difference / (GI_DETAIL_SPREADS * error + GI_DETAIL_RELATIVE * level + GI_DETAIL_FLOOR);
	// Differently colored lights can have the same luminance; hue counts for less where the light is within its error.
	float3 hue = abs(a / (max3(a.r, a.g, a.b) + error + GI_DETAIL_FLOOR) - b / (max3(b.r, b.g, b.b) + error + GI_DETAIL_FLOOR));
	stop = max(stop, 1.39 * max3(hue.r, hue.g, hue.b) / (.035 + GI_DETAIL_SPREADS * error / (level + GI_DETAIL_FLOOR)));
	if (edges) {
		float both = (errorA * errorA + errorB * errorB) * heavy * heavy, least = .02 * level + GI_DETAIL_FLOOR;
		stop += difference * difference / (GI_DETAIL_EDGE * GI_DETAIL_EDGE * both + least * least);
	}
	return exp(-stop);
}
// mcopt.shade.ptgi.test.youngClamp (mc_gipixel_young_clamp; giFilterYoung in mcgifilter.h builds the temporal kernel with
// this constant set, and gi_young_excess below). A young history (a reset, a texel newly revealed, a model or entity, which
// keeps 80 frames at most and 32 while it moves) takes each new path at a large share, so one rare bright path shows as a
// speck for seconds, and in its first frames the spatial seed and the wide spatial steps spread it into a disc. Cutting
// such a path loses light: where a room is lit by the bounce of a small lit patch most of its light comes from such paths,
// and a plain clamp (the fresh sample limited as below) took 28% of that room's light and 38% of the patches' own, and
// 3.5% at the night porch (GI_YOUNG_ONLY). So the bright part is shared out instead:
//   - gi_young_excess: a fresh sample above GI_YOUNG_SPREAD over the strength times the second brightest fresh sample of
//     its surface in the 3x3 (its own counts) gives up what is above, times its youth y = 1 - (n - 1) / (GI_YOUNG_AGE - 1)
//     for the history of n frames it is about to take (giYoungAge: estimated from the previous history before the temporal
//     pass), so a block face's settled history (from GI_YOUNG_AGE frames on) gives up nothing. Anything real at least two
//     samples wide (light through a one-block window, a lamp's pool, a thin gap seen as a line) has a neighbour as bright
//     and keeps it;
//   - gi_filter_temporal: every texel takes its fresh sample less what it gives up plus equal shares of what every texel
//     of its surface within GI_YOUNG_REACH texels gives up, itself included, each divided by the number of texels that take
//     from it. The giver's youth travels with its part, so the takers gain exactly what the giver loses whatever their own
//     ages, and the frame's light is kept, only moved by up to three texels. Its seed taps take their sample less what they
//     give up plus this texel's shares. Each texel then enters its history at its own weight, so the accumulated image
//     keeps the light only approximately where ages differ. While the view moves the history is held at 32 to 64 frames,
//     so the sharing stays partly on (y about .5 to .75); the hue of an excess is kept.
// In the fixture's scenes it cuts the specks of the first 64 frames by 57% to 74% and moves the mean by under 0.3%; where
// neighbouring histories have different ages the frame's light changes by under 0.03% (GI_YOUNG_ONLY's conservation cases).
// Undefined, every branch on giYoung is compiled out and the kernel is the one without it.
constant bool giYoungSwitch [[function_constant(52)]];
constant bool giYoung = is_function_constant_defined(giYoungSwitch) && giYoungSwitch;
constant float GI_YOUNG_AGE = 128.;
constant float GI_YOUNG_SPREAD = 2.;
constant int GI_YOUNG_REACH = 3;
// mcopt.shade.ptgi.test.youngPrior (mcgiyoung.h): a young history is shown blended with the world-space light of the
// translucent light volume (ptgi_translucent.metal) at its surface, as if that light were priorFrames frames of history
// of its own, a weight that falls to nothing as the history reaches GI_PRIOR_FADE frames. Only what the spatial steps
// see changes (gi_filter_temporal writes it to a texture of its own, which the first step reads): the history itself
// keeps the texel's own samples alone, so a wrong prior is gone from the image within GI_PRIOR_FADE - 1 frames of a
// history, whatever it held. Undefined, nothing of it is compiled.
constant bool giYoungPriorSwitch [[function_constant(78)]];
constant bool giYoungPrior = is_function_constant_defined(giYoungPriorSwitch) && giYoungPriorSwitch;
// With 74 as well the prior is read per texel from an image instead (incident light per unit albedo, alpha its weight):
// the interface a finer world-space cache's lookup pass would write, which the fixtures fill from a reference to measure
// what such a cache could give (youngcompare.h). The game never sets it.
constant bool giYoungPriorImageSwitch [[function_constant(74)]];
constant bool giYoungPriorImage = giYoungPrior && is_function_constant_defined(giYoungPriorImageSwitch) && giYoungPriorImageSwitch;
constant bool giYoungPriorVolume = giYoungPrior && !giYoungPriorImage;
constant float GI_PRIOR_FADE = 16.;
// A spatial step's input is empty where its alpha says so: the history length from the temporal pass (step 1), then
// 1 + sigma, or with the detail switch the standard error itself, which is never stored as zero.
static bool giFilterEmpty(float alpha, uint step) {
	return giDetail && step > 1 ? alpha <= 0. : alpha < .5;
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
// A light edit (a lamp placed, removed or switched; mcopt.shade.ptgi.test.lightEdits): entries 4 to 7 of the edits, on
// the frame that publishes it, each the changed cells and the change in source power (maximum.w). Unlike a shape edit
// it moves the light of receivers far from it, by a share that falls with the square of the distance, so the answer
// goes by that share and not by distance: the most the edit can add or take at this receiver over the receiver's
// settled light. The most is the inverse-square bound of the power, facing the lamp (a receiver turned away counts
// GI_LIGHT_EDIT_BOUNCE of it: its light from the lamp comes off the surfaces around), times GI_LIGHT_EDIT_GAIN for
// the lamp's light off the room, which in a closed room is about as much again as arrives directly. The receiver then
// keeps one frame of history plus GI_LIGHT_EDIT_LEFT over its share above GI_LIGHT_EDIT_LEAST: light that could be
// all the lamp's starts anew, as the untraced lighting does; a share of 5% keeps two frames; under 2% nothing
// changes. What the history still holds from before is then about GI_LIGHT_EDIT_LEFT of the settled level at most,
// and falls as the frames since add up. With GI_LIGHT_EDIT_LEFT at .1 a tenth of a removed lamp's light stayed for a
// second (GI_LIGHT_EDITS, lightedits.h); without the gain a receiver the lamp gave a fifth kept half of it.
// Only receivers the lamp can reach count. One that sees the changed cells (giEditSight) counts as above. One that
// does not, but stands in the lamp's room in the shadow of a pillar or a block, still has the lamp's light off the
// walls: in the detail fixture's closed room that was a twentieth of all the light, kept for seconds while only
// sight of the lamp counted. So a receiver without sight counts the turned-away share if it sees a point that sees
// the cells: one of five in front of its own surface (GI_LIGHT_EDIT_AHEAD blocks out along the normal and to four
// sides, at that point's distance), or one of six beside the lamp (the same distance out along each axis), which a
// pillar or a block in the way does not cover. A receiver behind a wall finds no such point, and light that reaches
// it round a corner is not found either (beside a doorway to the lamp's room the fixture has receivers whose light
// changes by 5% to 25% that way; places where the lamp's light lands, walked from the lamp, did not reach them).
// So for a lamp switched once the trace's own restart stays in force beside this one (giPixelTrace), and this one
// only ever shortens a history further.
// The same lamps switching again within a second are a clock (minimum.w 2, giPixelTrace): the trace's restart is
// then withheld, the least share and the frames kept are GI_LIGHT_EDIT_REPEAT times larger, and so only receivers
// the lamp lights for a good part follow it; the rest, and those behind a wall, keep their history through the
// blinking.
constant float GI_LIGHT_EDIT_LEFT = .03;
constant float GI_LIGHT_EDIT_LEAST = .02;
constant float GI_LIGHT_EDIT_BOUNCE = .3;
constant float GI_LIGHT_EDIT_GAIN = 2.;
constant float GI_LIGHT_EDIT_AHEAD = 2.5;
constant float GI_LIGHT_EDIT_REPEAT = 4.;
static float giLightEditHistory(float3 local, float3 normal, float mean, constant GiChangedRegion *edits, device const uint *cellStorage,
                                int side) {
	GiGrid cells = giGrid(cellStorage);
	float3 from = local + .02 * normal;
	float allowance = edits[0].minimum.w > 1.5 ? GI_LIGHT_EDIT_REPEAT : 1., least = allowance * GI_LIGHT_EDIT_LEAST;
	float share = 0;
	for (uint i = 0; i < 4; i++) {
		constant GiChangedRegion &edit = edits[i];
		if (edit.minimum.w <= 0) continue;
		float3 low = edit.minimum.xyz, high = edit.maximum.xyz, middle = .5 * (low + high);
		float3 nearest = clamp(from, low, high), d = nearest - from, m = middle - from;
		float d2 = dot(d, d);
		float facing = max(dot(normal, d) / sqrt(max(d2, 1e-6)), dot(normal, m) / max(length(m), 1e-3));
		float power = GI_LIGHT_EDIT_GAIN * edit.maximum.w / max(mean, 1e-7);
		float part = power * max(facing, GI_LIGHT_EDIT_BOUNCE) / max(d2, .25);
		if (part <= least) continue;
		if (giEditSight(from, nearest, low, high, cells, side) || giEditSight(from, middle, low, high, cells, side)) {
			share += part;
			continue;
		}
		float3 across = normalize(cross(normal, abs(normal.y) > .5 ? float3(1, 0, 0) : float3(0, 1, 0))), along = cross(normal, across);
		float best = 0;
		for (int probe = 0; probe < 5; probe++) {
			float3 offset = probe == 0 ? normal : .7071 * (normal + (probe < 3 ? across : along) * (probe & 1 ? 1. : -1.));
			float3 ahead = from + GI_LIGHT_EDIT_AHEAD * offset;
			nearest = clamp(ahead, low, high);
			d = nearest - ahead;
			part = power * GI_LIGHT_EDIT_BOUNCE / max(dot(d, d), .25);
			if (part > max(best, least) && giEditSight(from, ahead, float3(-2), float3(-1), cells, side) &&
			    (giEditSight(ahead, nearest, low, high, cells, side) || giEditSight(ahead, middle, low, high, cells, side)))
				best = part;
		}
		// And towards six points beside the lamp that the lamp lights: what a small thing in the way does not cover.
		part = power * GI_LIGHT_EDIT_BOUNCE / max(d2, .25);
		for (int probe = 0; probe < 6 && part > max(best, least); probe++) {
			float3 offset = 0;
			offset[probe >> 1] = probe & 1 ? 1. : -1.;
			float3 beside = middle + (.5 * (high - low) + GI_LIGHT_EDIT_AHEAD) * offset;
			if (giEditSight(beside, middle, low, high, cells, side) && giEditSight(from, beside, float3(-2), float3(-1), cells, side)) best = part;
		}
		share += best;
	}
	return share > least ? 1. + allowance * GI_LIGHT_EDIT_LEFT / (share - least) : 1e9;
}
// giYoung: the seed's surface tests (class, normal, plane; not the partial blocks' strips), symmetric, so a texel shares
// out only to those that take from it. The cheap tests first.
struct GiYoungTexel {
	float4 n; // the normal, and the receiver class
	float3 position;
};
static GiYoungTexel giYoungTexel(uint2 xy, constant GiPixelParams &p, texture2d<half, access::read> normals, texture2d<float, access::read> depths) {
	GiYoungTexel t;
	t.n = float4(normals.read(xy));
	t.position = giFilterPosition(xy, depths.read(xy).x, p, t.n.w);
	t.n.w = giReceiverClass(t.n.w);
	return t;
}
static bool giYoungSame(GiYoungTexel a, uint2 uv, constant GiPixelParams &p, texture2d<half, access::read> raw,
                        texture2d<half, access::read> normals, texture2d<float, access::read> depths) {
	float4 n = float4(normals.read(uv));
	if (giReceiverClass(n.w) != a.n.w || dot(a.n.xyz, n.xyz) < .94 || raw.read(uv).a < GI_SAMPLE_FLOOR) return false;
	float3 delta = giFilterPosition(uv, depths.read(uv).x, p, n.w) - a.position;
	return max(abs(dot(delta, a.n.xyz)), abs(dot(delta, n.xyz))) < .06;
}
static float3 giYoungLight(uint2 xy, uint separateHand, texture2d<half, access::read> raw, texture2d<half, access::read> albedo,
                           texture2d<half, access::read> handDirect) {
	float3 light = float3(raw.read(xy).rgb);
	if (separateHand) light = max(0., light - float3(handDirect.read(xy).rgb));
	return giIncidentLight(light, float3(albedo.read(xy).rgb));
}
// The giver's youth y = 1 - (n - 1) / (GI_YOUNG_AGE - 1) for the history of n frames gi_filter_temporal will give it,
// estimated before that pass: the count of the previous history at the reprojected texel plus one, where that texel held
// the same surface (else 1: a reset, a reactive or newly revealed texel), capped as a moving view caps it. Only how much
// is shared out depends on it, never whether the light is kept: givers and takers read the same value.
static float giYoungAge(uint2 xy, uint2 size, constant GiPixelParams &p, uint reset, float2 jitterMotion, GiYoungTexel self,
                        texture2d<half, access::read> motion, texture2d<half, access::read> reactive,
                        texture2d<half, access::read> oldColor, texture2d<uint, access::read> oldSurface) {
	float reactivity = float(reactive.read(xy).x);
	if (reset || reactivity >= .999) return 1;
	float2 velocity = float2(motion.read(xy).xy);
	float2 displacement = abs(velocity - jitterMotion);
	float travel = max(displacement.x, displacement.y);
	int2 at = int2(floor(float2(xy) + velocity - (1 - smoothstep(.025, .25, travel)) * jitterMotion + .5));
	float3 pos = self.position;
	if (self.n.w == 1 && p.movers.y) pos -= giEntityTranslation(pos, p);
	float4 old = p.prevViewProj * float4(pos, 1);
	if (any(at < 0) || any(at >= int2(size)) || old.w <= 0 || !giFilterAccept(oldSurface.read(uint2(at)).x, self.n, old.z / old.w)) return 1;
	float count = min(1 + float(oldColor.read(uint2(at)).a), mix(GI_YOUNG_AGE, 2., reactivity));
	count = min(count, mix(GI_YOUNG_AGE, 32., smoothstep(.03, .5, travel)));
	return saturate(1 - (count - 1) / (GI_YOUNG_AGE - 1));
}
// The part of each fresh sample over its bound that it gives up (its excess times its youth), and one over the number of
// texels it is shared among.
static half4 giYoungExcessAt(uint2 xy, uint2 size, constant GiPixelParams &p, float strength, uint separateHand, uint reset, float2 jitterMotion,
                             texture2d<half, access::read> raw, texture2d<half, access::read> albedo,
                             texture2d<half, access::read> normals, texture2d<float, access::read> depths,
                             texture2d<half, access::read> handDirect, texture2d<half, access::read> motion, texture2d<half, access::read> reactive,
                             texture2d<half, access::read> oldColor, texture2d<uint, access::read> oldSurface, bool fast) {
	if (raw.read(xy).a < GI_SAMPLE_FLOOR) return half4(0);
	const float3 luma = float3(.2126, .7152, .0722);
	GiYoungTexel self = giYoungTexel(xy, p, normals, depths);
	// fast (mcopt.shade.ptgi.test.youngTiles): the youth first (a few reads): a settled history gives nothing up whatever
	// its neighbours hold, so most texels of a held view skip the bound's 3x3 taps below. The same value as testing the
	// bound first, as without it: either test alone gives 0.
	float young = fast ? giYoungAge(xy, size, p, reset, jitterMotion, self, motion, reactive, oldColor, oldSurface) : 1.;
	if (young <= 0) return half4(0);
	float3 own = giYoungLight(xy, separateHand, raw, albedo, handDirect);
	float level = dot(own, luma), brightest = level, next = 0;
	// The bound needs only a fair neighbourhood: the class and normal decide it, without the plane test or the held light.
	for (int y = -1; y <= 1; y++) for (int x = -1; x <= 1; x++) {
		int2 tap = int2(xy) + int2(x, y);
		if (!(x || y) || any(tap < 0) || any(tap >= int2(size))) continue;
		uint2 uv = uint2(tap);
		float4 sample = float4(raw.read(uv)), normal = float4(normals.read(uv));
		if (sample.a < GI_SAMPLE_FLOOR || giReceiverClass(normal.w) != self.n.w || dot(self.n.xyz, normal.xyz) < .94) continue;
		float l = dot(giIncidentLight(sample.rgb, float3(albedo.read(uv).rgb)), luma);
		next = max(next, min(l, brightest));
		brightest = max(brightest, l);
	}
	float bound = GI_YOUNG_SPREAD / max(strength, 1e-3) * next;
	if (level <= bound) return half4(0);
	if (!fast) young = giYoungAge(xy, size, p, reset, jitterMotion, self, motion, reactive, oldColor, oldSurface);
	if (young <= 0) return half4(0);
	// Only a texel with an excess counts those it shares it among (a texel without one is read by no one).
	float sharers = 1;
	for (int y = -GI_YOUNG_REACH; y <= GI_YOUNG_REACH; y++) for (int x = -GI_YOUNG_REACH; x <= GI_YOUNG_REACH; x++) {
		int2 tap = int2(xy) + int2(x, y);
		if (!(x || y) || any(tap < 0) || any(tap >= int2(size))) continue;
		sharers += float(giYoungSame(self, uint2(tap), p, raw, normals, depths));
	}
	return half4(half3(min(own * (1 - bound / level) * young, 60000.)), half(1 / sharers));
}
// GI_YOUNG_TILE texels square: one flag per tile of the excess image, set where any texel of the tile gives up light, so
// the temporal pass skips its gather where no tile under its window has a giver (the same sum: every share it would skip
// is zero). The kernel is dispatched in GI_YOUNG_TILE x GI_YOUNG_TILE threadgroups, one per tile.
constant uint GI_YOUNG_TILE = 8;
kernel void gi_young_excess(constant GiPixelParams &p [[buffer(0)]], constant float &strength [[buffer(1)]], constant uint &separateHand [[buffer(2)]],
                            constant uint &reset [[buffer(3)]], constant float2 &jitterMotion [[buffer(4)]],
                            texture2d<half, access::read> raw [[texture(0)]], texture2d<half, access::read> albedo [[texture(1)]],
                            texture2d<half, access::read> normals [[texture(2)]], texture2d<float, access::read> depths [[texture(3)]],
                            texture2d<half, access::read> handDirect [[texture(4)]], texture2d<half, access::write> excess [[texture(5)]],
                            texture2d<half, access::read> motion [[texture(6)]], texture2d<half, access::read> reactive [[texture(7)]],
                            texture2d<half, access::read> oldColor [[texture(8)]], texture2d<uint, access::read> oldSurface [[texture(9)]],
                            texture2d<uint, access::write> tiles [[texture(10)]], constant uint &fast [[buffer(5)]],
                            uint2 xy [[thread_position_in_grid]], uint2 group [[threadgroup_position_in_grid]],
                            uint lane [[thread_index_in_threadgroup]]) {
	uint2 size = uint2(p.screen.zw);
	bool inside = all(xy < size), gives = false;
	if (inside) {
		half4 value = giYoungExcessAt(xy, size, p, strength, separateHand, reset, jitterMotion, raw, albedo, normals, depths, handDirect,
		                              motion, reactive, oldColor, oldSurface, fast != 0);
		excess.write(value, xy);
		gives = any(value.rgb != 0);
	}
	threadgroup atomic_uint tileGives;
	if (lane == 0) atomic_store_explicit(&tileGives, 0u, memory_order_relaxed);
	threadgroup_barrier(mem_flags::mem_threadgroup);
	if (gives) atomic_store_explicit(&tileGives, 1u, memory_order_relaxed);
	threadgroup_barrier(mem_flags::mem_threadgroup);
	if (lane == 0 && all(group < uint2(tiles.get_width(), tiles.get_height())))
		tiles.write(uint4(atomic_load_explicit(&tileGives, memory_order_relaxed)), group);
}
// The settled history limit of a still block face under reactivity r (gi_filter_temporal): the steady limit at r 0, 80 frames
// from r 1/78 on (mix(80, 2, r) is then 79 frames or fewer), and between the two for the least reactivities, so that a
// texel's limit does not fall from the steady limit (up to 320) to 80 for any reactivity at all (giActorReactivity in
// ptgi_pixel.metal sets its least values for that).
static float giSettledLimit(float steady, float reactivity) {
	return mix(steady, 80., saturate(78. * reactivity));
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
    texture2d<half, access::read> youngExcess [[texture(14), function_constant(giYoung)]],
    texture3d<half> priorVolume [[texture(15), function_constant(giYoungPriorVolume)]],
    texture2d<half, access::read> priorImage [[texture(17), function_constant(giYoungPriorImage)]],
    texture2d<half, access::write> priorShown [[texture(16), function_constant(giYoungPrior)]],
    constant float &priorFrames [[buffer(9), function_constant(giYoungPrior)]],
    texture2d<uint, access::read> youngTiles [[texture(18), function_constant(giYoung)]],
    constant uint &youngTilesOn [[buffer(10), function_constant(giYoung)]], uint2 xy [[thread_position_in_grid]]) {
	uint2 size = uint2(p.screen.zw);
	if (any(xy >= size)) return;
	float4 sample = float4(raw.read(xy));
	if (sample.a < .5) {
		if (alternateMode) alternate.write(uint4(0), xy);
		if (giYoungPrior) priorShown.write(half4(0), xy);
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
	// GI_YOUNG_SKIP: the path kernel traced nothing here this frame (GI_YOUNG_SKIPPED).
	bool skipped = GI_YOUNG_SKIP && sample.a < GI_SAMPLE_FLOOR, hadHistory = false;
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
			hadHistory = true;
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
			float settled = planeHistory && travel < 1./512. ? giSettledLimit(steady, reactivity) : 80.;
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
			if (edits[4].minimum.w > 0)
				count = min(count, giLightEditHistory(position - p.grid.xyz, n.xyz, historyMean, edits + 4, cellStorage, int(p.grid.w)));
			historySecond = previousSecond / total;
			historyFast = fastWeight > 0 ? previousFast / fastWeight : 0;
		}
	}
	// giYoung: every texel takes its fresh sample less what it gives up, plus its shares of what the texels of its surface
	// around it give up. Each giver's part already carries its own youth (gi_young_excess), so what the takers gain is
	// exactly what the giver loses, whatever the takers' ages: the frame's light is kept.
	float3 youngShares = 0;
	if (giYoung && !skipped) { // (a texel that skipped neither gives nor takes: gi_young_excess counts it out)
		GiYoungTexel self = {float4(n.xyz, n.w), position};
		float4 mine = float4(youngExcess.read(xy));
		youngShares = mine.rgb * mine.a;
		// (mcopt.shade.ptgi.test.youngTiles: no tile under the window has a giver, so every share below would be zero)
		bool givers = true;
		if (youngTilesOn) {
			uint2 low = uint2(max(int2(xy) - GI_YOUNG_REACH, 0)) / GI_YOUNG_TILE, high = min(xy + uint(GI_YOUNG_REACH), size - 1) / GI_YOUNG_TILE;
			givers = youngTiles.read(low).x || youngTiles.read(uint2(high.x, low.y)).x || youngTiles.read(uint2(low.x, high.y)).x ||
			         youngTiles.read(high).x;
		}
		if (givers)
		for (int y = -GI_YOUNG_REACH; y <= GI_YOUNG_REACH; y++) for (int x = -GI_YOUNG_REACH; x <= GI_YOUNG_REACH; x++) {
			int2 tap = int2(xy) + int2(x, y);
			if (!(x || y) || any(tap < 0) || any(tap >= int2(size))) continue;
			float4 share = float4(youngExcess.read(uint2(tap)));
			if (all(share.rgb == 0) || !giYoungSame(self, uint2(tap), p, raw, normals, depths)) continue;
			youngShares += share.rgb * share.a;
		}
		if (any(mine.rgb > 0) || any(youngShares > 0)) {
			estimate = max(estimate - mine.rgb, 0.) + youngShares;
			float level = dot(estimate, float3(.2126, .7152, .0722));
			second = level * level;
			daylight = saturate(2. - sample.a) * level;
		}
	}
	// GI_TRY_FILTER keeps a second, four-frame mean of this texel's fresh rays beside its
	// history. Both estimate the same light, whatever the noise looks like, so they part only
	// when the light changes: a lamp moved, dimmed or went away. The history then restarts
	// short enough to follow, and the spatial seed below fills its first frames.
	bool tryFilter = (p.control.x & GI_TRY_FILTER) != 0 && !skipped;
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
		float own = skipped ? 0. : 4.; // (GI_YOUNG_SKIP: a texel without a sample seeds from its neighbours alone)
		float3 sum = own * estimate;
		float sumSecond = own * second, sumDaylight = own * daylight;
		float weight = own, votes = 1, above = 0, below = 0;
		for (int y = -1; y <= 1; y++) for (int x = -1; x <= 1; x++) {
			if (!(x || y)) continue;
			int2 tap = int2(xy) + int2(x, y);
			if (any(tap < 0) || any(tap >= int2(size))) continue;
			uint2 uv = uint2(tap);
			float4 neighbor = float4(raw.read(uv));
			float4 normal = float4(normals.read(uv));
			if (neighbor.a < GI_SAMPLE_FLOOR || giReceiverClass(normal.w) != n.w || dot(n.xyz, normal.xyz) < .94) continue;
			float3 delta = giFilterPosition(uv, depths.read(uv).x, p, normal.w) - position;
			half4 tapMaterial = albedo.read(uv);
			if (giPartialPower(tapMaterial.a) != partial) continue;
			if (partial && (dot(delta,delta) > 2.25 || !giPartialSupport(coord,giPartialKey(position+delta-planeOrigin.xyz,position+delta,normal.xyz,tapMaterial.a,cellStorage,p,planeOrigin.w != 0), giCardinalAxis(surfaceKey)))) continue;
			float plane = max(abs(dot(delta, normal.xyz)), abs(dot(delta, n.xyz)));
			float w = (x && y ? 1. : 2.) * (1 - smoothstep(.015, .06, plane));
			float3 incoming = neighbor.rgb;
			if (separateHand) incoming = max(0., incoming - float3(handDirect.read(uv).rgb));
			float3 irradiance = giIncidentLight(incoming, float3(tapMaterial.rgb));
			// giYoung: a tap's own shares are not gathered; this texel's stand in for them, so the seed keeps the light.
			if (giYoung)
				irradiance = max(irradiance - float3(youngExcess.read(uv).rgb), 0.) + youngShares;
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
		if (count <= 8. && weight > 0) {
			estimate = sum / weight;
			second = sumSecond / weight;
			daylight = sumDaylight / weight;
		}
	}
	if (tryFilter) fast = float(as_type<half>(ushort((as_type<ushort>(half(min(fast, 60000.))) & ~1u) | uint(parted))));
	if (skipped && hadHistory) {
		// GI_YOUNG_SKIP: no sample this frame, so the history stays as it was and its length does not advance.
		estimate = historyColor;
		second = historySecond;
		daylight = historyDaylight;
		count = max(count - 1., 1.);
	} else {
		estimate = mix(historyColor, estimate, 1 / count);
		second = mix(historySecond, second, 1 / count);
		daylight = mix(historyDaylight, daylight, max(1 / count, GI_DAYLIGHT_RATE));
	}
	color.write(half4(half3(min(estimate, 60000.)), half(count)), xy);
	if (giYoungPrior) {
		// The prior counts as priorFrames frames of history while the history is young, nothing from GI_PRIOR_FADE frames
		// on; times the volume's coverage there (none outside it or where it has no open cell beside the surface).
		float3 shown = estimate;
		float k = priorFrames * saturate((GI_PRIOR_FADE - count) / (GI_PRIOR_FADE - 1.));
		if (k > 0) {
			float4 prior = giYoungPriorImage ? float4(priorImage.read(xy)) : giTranslucentLight(priorVolume, p.grid.xyz, position, n.xyz);
			float w = k * prior.a;
			if (w > 0) shown = (w * prior.rgb + count * estimate) / (w + count);
		}
		priorShown.write(half4(half3(min(shown, 60000.)), half(count)), xy);
	}
	// The linear second moment measures intermittent bright paths. Its logarithmic
	// storage fits the full half-float radiance range without squaring into infinity.
	float mean = dot(estimate, float3(.2126, .7152, .0722));
	float error = sqrt(max(second - mean*mean, 0.) / max(1., count-1));
	float sigma = count < 4 ? 64. : .035 + 8. * log2(1 + 16*error/(1 + 16*mean));
	// The detail switch's spatial steps take the standard error itself (the history never reads this channel back).
	if (giDetail) sigma = count < 4 ? 60000. : clamp(error * (1. + GI_DETAIL_YOUNG / count), 1.2e-7, 60000.);
	moments.write(half4(half(log2(1 + 256*second)), half(sigma), half(min(fast, 60000.)), half(min(daylight, 60000.))), xy);
	surface.write(uint4(surfaceKey, coord, 0, 0), xy);
}
// Terrain and model surfaces have different geometric tests. Specialize the traversal
// so a block face can reject its neighbor from the packed guide before fetching color.
template <bool Terrain>
static float3 giFilterGather(
    uint2 xy, uint2 size, uint step, uint2 packed, float4 n, float3 pos, float sigma, float4 center,
    constant GiPixelParams &p, texture2d<half, access::read> input, texture2d<uint, access::read> guides,
    texture2d<half, access::read> moments, texture2d<half, access::read> normals, texture2d<float, access::read> depths,
    thread float &spread) {
	// giDetail: the squared weights over the taps' squared errors, and the weight the centre gave away.
	float given = 0, squares = 0;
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
	// giDetail: the taps that pass the geometry tests, kept until each can be tested with the one opposite it.
	float3 tapColor[9];
	float tapSigma[9], tapWeight[9] = {0, 0, 0, 0, 0, 0, 0, 0, 0};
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
			if (giFilterEmpty(other.a, step)) continue;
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
		float otherSigma = step == 1 ? float(moments.read(uv).y) : giDetail ? other.a : other.a - 1;
		if (giDetail) {
			if (Terrain) w *= 1 + (x && y ? float(x * y) * tangentWeights.y : x ? tangentWeights.x : -tangentWeights.x);
			int k = (y + 1) * 3 + x + 1;
			tapColor[k] = other.rgb;
			tapSigma[k] = otherSigma;
			tapWeight[k] = w;
			continue;
		} else {
		// Differently colored lights can have the same luminance. The offset
		// suppresses hue differences in dark, noisy irradiance estimates.
		float3 chroma = other.rgb / (.0625 + max3(other.r, other.g, other.b));
		float3 difference = abs(chroma - centerChroma);
		float edge = max(abs(giFilterLogLight(other.rgb) - logCenter), 2. * max3(difference.r, difference.g, difference.b));
		w *= exp2(-edge / max(sigma, otherSigma));
		}
		if (Terrain) w *= 1 + (x && y ? float(x * y) * tangentWeights.y : x ? tangentWeights.x : -tangentWeights.x);
		radiance += (other.rgb - center.rgb) * (w / 16);
		if (giDetail) {
			given += w / 16;
			squares += (w / 16) * (w / 16) * otherSigma * otherSigma;
		}
	}
	if (giDetail) {
		for (int k = 0; k < 9; k++) {
			if (tapWeight[k] <= 0.) continue;
			bool paired = tapWeight[8 - k] > 0.;
			float3 against = paired ? .5 * (tapColor[k] + tapColor[8 - k]) : tapColor[k];
			float w = tapWeight[k] * giDetailStop(center.rgb, against, sigma, paired ? max(tapSigma[k], tapSigma[8 - k]) : tapSigma[k], step > 1);
			radiance += (tapColor[k] - center.rgb) * (w / 16);
			given += w / 16;
			squares += (w / 16) * (w / 16) * tapSigma[k] * tapSigma[k];
		}
		spread = sqrt((1 - given) * (1 - given) * sigma * sigma + squares);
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
	if (giFilterEmpty(center.a, step)) {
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
	float sigma = step == 1 ? float(moments.read(xy).y) : giDetail ? center.a : center.a - 1;
	float spread = sigma; // giDetail: the standard error of this step's output
	float3 radiance = terrain
	    ? giFilterGather<true>(xy, size, step, packed, n, pos, sigma, center, p, input, guides, moments, normals, depths, spread)
	    : giFilterGather<false>(xy, size, step, packed, n, pos, sigma, center, p, input, guides, moments, normals, depths, spread);
	if (step == 4) {
		radiance *= float3(albedo.read(xy).rgb);
		if (separateHand) radiance += float3(handDirect.read(xy).rgb);
	}
	result.write(half4(half3(clamp(radiance, 0., 60000.)), step == 4 ? 1 : giDetail ? half(clamp(spread, 1.2e-7, 60000.)) : half(1 + sigma)), xy);
}
