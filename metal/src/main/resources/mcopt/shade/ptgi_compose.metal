// Copyright 2026 mcopt-shade contributors. Apache-2.0.
struct GiFullscreen {
	float4 position [[position]];
};
vertex GiFullscreen gi_pixel_vs(uint id [[vertex_id]]) {
	GiFullscreen o;
	o.position = float4(id == 1 ? 3 : -1, id == 2 ? 3 : -1, 0, 1);
	return o;
}
// Geometry-aware upsampling interpolates irradiance, then applies the full-resolution material.
// Rejecting different planes/normals keeps coloured light from crossing silhouette edges.
static float3 giUnproject(float2 pixel, float depth, constant GiPixelParams &p) {
	float4 h = p.invViewProj * float4(pixel / p.screen.xy * 2 - 1, depth, 1);
	return h.xyz / max(abs(h.w), 1e-8) * sign(h.w);
}
// Neighboring full-resolution pixels reuse the same reduced-resolution samples.
// Keep the original six half floats bit-for-bit and precompute a signed plane
// coordinate only for axis-aligned terrain. Plants and actors keep raster depth.
constant bool giPackedTapsSwitch [[function_constant(12)]];
constant bool giPackedTaps = is_function_constant_defined(giPackedTapsSwitch) ? giPackedTapsSwitch : false;
constant uint giInvalidTap = 0xffffffffu;
kernel void gi_prepare_compose(constant GiPixelParams &p [[buffer(0)]],
                               texture2d<half, access::read> filtered [[texture(0)]],
                               texture2d<half, access::read> raw [[texture(1)]],
                               texture2d<half, access::read> albedo [[texture(2)]],
                               texture2d<half, access::read> normals [[texture(3)]],
                               texture2d<float, access::read> depth [[texture(4)]],
                               texture2d<uint, access::write> taps [[texture(5)]],
                               uint2 uv [[thread_position_in_grid]]) {
	if (any(uv >= uint2(p.screen.zw))) return;
	if (raw.read(uv).a < .5h) {
		taps.write(uint4(0, 0, 0, giInvalidTap), uv);
		return;
	}
	half4 normal = normals.read(uv);
	float geometry = depth.read(uv).x;
	if (normal.w <= 0 || normal.w == 2) {
		float2 src = giObservedRaster(uv, float(normal.w), p);
		geometry = dot(giUnproject(src, geometry, p), float3(normal.xyz));
	}
	uint3 radiance = uint3(as_type<ushort3>(filtered.read(uv).rgb));
	uint3 diffuse = uint3(as_type<ushort3>(albedo.read(uv).rgb));
	taps.write(uint4((radiance << 16) | diffuse, as_type<uint>(geometry)), uv);
}
// Self-emission is a full-resolution material property, independent of normal
// shading, AO, bounce strength, light sampling, and neural reconstruction. The
// raster guide carries the unlit/lit albedo ratio; material retains RGB fog and
// wet-film transmission. Normalizing by the face's mean texture preserves its
// detail. Visible brightness has its own calibration; ray hits retain physical
// estimator consistency with the light-directed surface samples.
// mcopt.shade.ptgi.test.materials: a built-in emission mask's value (0 to 1) at a point of a block face, as giAuthoredPower
// reads it; 0 where the face has none.
static float giComposeMask(device const GiCell &cell, float3 local, float3 normal, device const GiDetail *details,
                           device const uint *texels) {
	uint axis = abs(normal.x) > .5 ? 0 : abs(normal.y) > .5 ? 1 : 2;
	float id = cell.faces[axis * 2 + uint(normal[axis] > 0)].w;
	if (id < 2) return 0;
	GiDetail m = details[uint(id) - 2];
	if (!m.texture.w) return 0;
	float4 q = float4(local, 1);
	float2 uv = saturate(float2(dot(m.u, q), dot(m.v, q)));
	uint2 size = m.texture.yz, texel = min(uint2(uv * float2(size)), size - 1);
	uint index = texel.x + size.x * texel.y;
	return float((texels[m.texture.w - 1 + index / 4] >> (8 * (index % 4))) & 255u) / 255.0;
}
// mcopt.shade.ptgi.test.look.emitters: an emitting full cube's visible face keeps the raster's colour (the author's glow on its
// bright texels and its own block light), as primary lava does, instead of the raster less its glow plus the traced emission.
// Not a block vanilla draws full-bright (giFullBrightRaster: magma): its raster face is lit at sky and block light 15
// whatever its own level, so it composes as with the switch off (with the materials, its cracks glow and its crust is lit).
constant bool giLookEmittersSwitch [[function_constant(61)]];
constant bool giLookEmitters = is_function_constant_defined(giLookEmittersSwitch) && giLookEmittersSwitch;
static float3 giPrimaryEmission(float3 position, float3 normal, float3 material, float unlitRatio,
                                GiGrid cells, constant GiPixelParams &p, thread bool &fluid, thread bool &keepRaster,
                                device const GiDetail *details = nullptr, device const uint *texels = nullptr) {
	float3 local = position - p.grid.xyz;
	int side = int(p.grid.w);
	int3 solid = int3(floor(local - normal * .03)), air = int3(floor(local + normal * .03));
	if (any(solid < 0) || any(solid >= side) || any(air < 0) || any(air >= side))
		return 0;
	device const GiCell &cell = cells[giIndex(uint3(solid), side)];
	fluid = cell.albedo.w == 4;
	if (cell.albedo.w != 1 || cell.emission.w == 2 || !any(cell.emission.rgb > 0))
		return 0;
	float neighbor = cells[giIndex(uint3(air), side)].albedo.w;
	if (neighbor != 0 && neighbor != 2)
		return 0;
	float3 glow = material * unlitRatio / max(giMaterial(cell, normal), .01) * (cell.emission.rgb * GI_VISIBLE_POWER);
	// A block with a built-in emission mask (mcopt.shade.ptgi.test.materials, code 3) shows the switch-off glow, texel for
	// texel, on its glowing texels only: magma's cracks glow as before and its crust is lit like any surface, a furnace's
	// fire glows and its stone does not. Nothing is concentrated: the mask only removes glow.
	// With look.emitters on the whole face keeps the raster's colour (the caller returns it for any glow), masked or not.
	keepRaster = giLookEmitters && !giFullBrightRaster(cell.sky.y);
	if (GI_MATERIALS && cell.emission.w == 3 && !keepRaster) glow *= giComposeMask(cell, local - float3(solid), normal, details, texels);
	return glow;
}
constant bool giStoreWaterLight [[function_constant(7)]];
// mcopt.shade.ptgi.test.highlights: add the specular highlights gi_pixel_highlights wrote (ptgi_highlights.metal).
constant bool giHighlightsSwitch [[function_constant(46)]];
constant bool giHighlights = is_function_constant_defined(giHighlightsSwitch) && giHighlightsSwitch;
// The MetalFX upscale trial (mc_gipixel_metalfx_upscale, mcgimetalfxupscale.h; replay only): 1, the scaler's output is the
// light without its albedo at the render size; 2, it is the light with the trace grid's albedo, divided here by that of the
// accepted taps. The taps still decide which pixels take traced light.
constant int giUpscaledSwitch [[function_constant(90)]];
constant int giUpscaled = is_function_constant_defined(giUpscaledSwitch) ? giUpscaledSwitch : 0;
constant bool giUpscaledOn = giUpscaled != 0;
struct GiComposed {
	float4 scene [[color(0)]];
	float4 waterLight [[color(1), function_constant(giStoreWaterLight)]];
};
static GiComposed giComposeResult(float4 scene, float3 transported) {
	GiComposed result;
	result.scene = scene;
	if (giStoreWaterLight) result.waterLight = float4(min(max(transported, 0.0), max(scene.rgb, 0.0)), 0);
	return result;
}
// A solid cube proves continuity between two points on its own planar face.
// Adjacent cubes can share the face only when the cells in front are open.
static bool giContinuousCubeFace(float3 target, float3 donor, float3 normal, GiGrid cells, constant GiPixelParams &p) {
	float3 local = target - p.grid.xyz;
	float plane = dot(local, normal);
	if (abs(plane - round(plane)) >= .015) return false;
	int3 a = int3(floor(local - .003 * normal));
	int3 b = int3(floor(donor - p.grid.xyz - .003 * normal));
	int3 delta = abs(a - b);
	if (delta.x + delta.y + delta.z > 1) return false;
	int3 frontA = a + int3(normal), frontB = b + int3(normal);
	int side = int(p.grid.w);
	if (any(min(min(a, b), min(frontA, frontB)) < 0) || any(max(max(a, b), max(frontA, frontB)) >= side)) return false;
	if (cells[giIndex(uint3(a), side)].albedo.w != 1 || cells[giIndex(uint3(frontA), side)].albedo.w != 0) return false;
	return all(a == b) || (cells[giIndex(uint3(b), side)].albedo.w == 1 && cells[giIndex(uint3(frontB), side)].albedo.w == 0);
}
// An opaque beam may continue through the next block. Accept that seam only
// when the same authored face spans both ends of the shared in-plane axis.
static bool giConnectedBakedDonor(float3 donor, int3 targetVoxel, float3 n, uint face,
                                  uint first, uint count, GiGrid cells, uint side, device const uint *registry) {
	int3 voxel = int3(floor(donor - .003 * n));
	int3 offset = abs(voxel - targetVoxel);
	if (any(offset != 0)) {
		if (offset.x + offset.y + offset.z != 1 || any(voxel < 0) || any(voxel >= int(side))) return false;
		uint seam = offset.x ? 0 : offset.y ? 1 : 2;
		if (n[seam] != 0) return false;
		device const GiCell &cell = cells[giIndex(uint3(voxel),side)];
		if (cell.albedo.w != 2 || cell.sky.z != -float(first+1) || cell.sky.w != float(count)) return false;
		device const ushort *quad = reinterpret_cast<device const ushort *>(registry+4) + 8 * face;
		if (quad[seam] != 0 || quad[seam+3] != 32768) return false;
	}
	return giBakedFace(donor, donor, voxel, n, face, 1, registry) == face;
}
// mcopt.shade.ptgi.test.look.lampTotal (ShadePixelGi; off when moverBounds[93].w, the ceiling k, is 0): the author's light at a
// pixel, the raster's replaced term (block light, sky fill and warm fill), taken as the whole of what lamps give it, with
// bounces. The traced light that replaces it is held under k times it (and under a floor, a level-2 lamp's light, where his
// is nil), by luminance, so its colour is kept: unchanged up to three quarters of the ceiling, then rounded into it by a
// tanh tangent there. moverBounds[94].w mixes it in (Java: the night), moverBounds[95].w is the floor per unit albedo.
static float giLampTotal(float3 light, float3 replaced, float3 albedo, float exposure, constant GiPixelParams &p) {
	float k = p.moverBounds[93].w, strength = saturate(p.moverBounds[94].w);
	if (!(k > 0) || !(strength > 0)) return 1;
	const float3 luminance = float3(.2126, .7152, .0722);
	float traced = dot(max(light, 0.0), luminance);
	float ceiling = max(k * dot(max(replaced, 0.0), luminance), p.moverBounds[95].w * dot(albedo, luminance) * exposure);
	float knee = .75 * ceiling;
	if (!(traced > knee)) return 1;
	float kept = knee + (ceiling - knee) * tanh((traced - knee) / max(ceiling - knee, 1e-20));
	return mix(1.0, kept / traced, strength);
}
// mcopt.shade.ptgi.test.look.lampPower's cave part (ShadePixelGi; off while moverBounds[87].w, the author's cave look at the
// eye, is 0): his cave look (mcopt.shade.caveLook) lights caves by a wider, cooler lamp curve; as one quantity, the room average
// of that curve over his plain one in the reference room (GiLampLight.CAVE), in his cave tint (moverBounds[88..90].w: that
// ratio times the tint over its luminance). A receiver takes it as far as his look reaches it: his strength at the eye, faded
// out by the sky light of the air cell in front of it from 0 to 5 (his shadeCaveSurface), as look.reach's cave part does.
static float3 giLampCave(float3 local, float3 normal, GiGrid cells, constant GiPixelParams &p) {
	float strength = p.moverBounds[87].w;
	if (!(strength > 0)) return 1;
	int side = int(p.grid.w);
	int3 air = int3(floor(local + .5 * normal));
	float sky = any(air < 0) || any(air >= side) ? 1. : cells[giIndex(uint3(air), uint(side))].sky.x;
	float cave = saturate(strength) * (1 - smoothstep(0., 5. / 15., sky));
	return mix(float3(1), float3(p.moverBounds[88].w, p.moverBounds[89].w, p.moverBounds[90].w), cave);
}
// A fallback body's faces (giFallbackBody: a shelf, chest, bed, anvil or hopper traced as its outline boxes) are its
// model's, which those boxes only approximate, so they show the raster's light as far as the trace finds it at the face
// (support: its own traced over its raster light, by luminance). Where the support is three quarters or more the face is
// lit and keeps the author's light exactly (a lit shelf front; a traced light brighter than his, which turned an anvil's
// faces light grey, is not shown); a quarter or less, it takes that share of his light, the traced light (a shelf's back in
// a dark nook, which vanilla's flood fill lights through the shelf, is lit as the nook's floor); between, a cubic joins the
// two with matching slopes, no steeper than twice the support's, so the face's own noise and gradients are not sharpened
// into edges. Returns the share kept.
static float giFallbackKeep(float support) {
	support = max(support, 0.0);
	const float a = .25, b = .75;
	if (support <= a) return support;
	if (support >= b) return 1;
	float t = (support - a) / (b - a), t2 = t * t, t3 = t2 * t;
	return (2 * t3 - 3 * t2 + 1) * a + (t3 - 2 * t2 + t) * (b - a) + (-2 * t3 + 3 * t2);
}
// Where the face itself is traced (bodyFaces 0, or 1 with no receiver beside it, gi_pixel_trace): the same on its own
// traced light, in the raster's colour.
static float3 giFallbackSupport(float3 light, float3 raster) {
	const float3 luminance = float3(.2126, .7152, .0722);
	return raster * giFallbackKeep(dot(max(light, 0.0), luminance) / max(dot(max(raster, 0.0), luminance), 1e-8));
}
// mcopt.shade.ptgi.test.playerSun (on by default; ShadePlayerGeometry, mcgipixel.m giPixelPlayerSun): in first person the game
// draws no part of the player, so the author's shadow map has no caster for the player's sun shadow (in third person his
// entity casters give it). This pass traces it: for each visible pixel, eight rays toward the sun (the light the raster's
// direct term uses, p.lightDir and p.sun) against the player's captured model alone (ptgi_player.metal's structure), spread
// as the author's soft shadows (shade_m2.metal shadeShadow2, PCSS) spread an entity's in his near cascade: parallel rays from
// a disc of his filter radius, the blocker's distance times his sun radius (tanSun, user.shadowSoftness), held between his
// least blur (minRadius, mcopt.shade.shadowMinBlur, at least .6 shadow texels) and his search width (16 tanSun in texels,
// 1.5 to 6), on Vogel's disc of eight turned per pixel and frame as his taps are, and sharpened by his contrast rule
// (k = 2 / radius in texels, between 1 and 3); the odd four taps only where the even four disagree. At half the render
// size (composition reads the texel over its pixel): at the full size it took 3.5 ms of a 1920x1080 frame with the
// shadow filling a fifth of the view (GI_PLAYER_SUN_COST). The blocker's distance is where this pixel's way to the sun enters the
// model's box. Writes the visibility, 1 where nothing of the player is in the way; composition takes that share of the
// sun off the pixel (giPlayerSunLoss). A pixel whose way to the sun misses the box, widened by the largest radius, traces
// nothing.
struct GiPlayerSunArgs {
	float4 lo, hi; // the model's box (camera-relative); lo.w tanSun, hi.w minRadius (blocks)
	float4 shape;  // x the author's near cascade's blocks per shadow texel, y the frame
};
kernel void gi_player_sun(constant GiPixelParams &p [[buffer(0)]], constant GiPlayerSunArgs &sun [[buffer(1)]],
                          primitive_acceleration_structure player [[buffer(2)]], device const GiActorArgs &args [[buffer(3)]],
                          texture2d<half, access::read> material [[texture(0)]], depth2d<float, access::read> depth [[texture(1)]],
                          texture2d<half, access::write> visibility [[texture(2)]], uint2 cell [[thread_position_in_grid]]) {
	if (any(cell >= uint2(visibility.get_width(), visibility.get_height()))) return;
	uint2 xy = min(2 * cell, uint2(depth.get_width(), depth.get_height()) - 1); // (half the render size: the pixel at its corner)
	float z = depth.read(xy);
	GiGuide guide = giUnpackGuide(material.read(xy).a);
	float3 l = normalize(p.lightDir.xyz);
	half seen = 1;
	if (z > 0 && guide.coverage > 0 && !guide.mirror && (guide.plant || dot(guide.normal, l) > 0)) {
		float3 position = giUnproject(float2(xy) + .5, z, p);
		float tanSun = sun.lo.w, texel = max(sun.shape.x, 1e-4);
		float search = clamp(tanSun * 16 / texel, 1.5, 6.) * texel, least = max(.6 * texel, min(sun.hi.w, search));
		float3 inverse = 1 / select(l, float3(1e-6), abs(l) < 1e-6);
		float3 t0 = (sun.lo.xyz - search - position) * inverse, t1 = (sun.hi.xyz + search - position) * inverse;
		float enter = max3(min(t0.x, t1.x), min(t0.y, t1.y), min(t0.z, t1.z)), leave = min3(max(t0.x, t1.x), max(t0.y, t1.y), max(t0.z, t1.z));
		if (leave >= max(enter, 0.0)) {
			float radius = clamp(max(enter, 0.0) * tanSun, least, search);
			float3 a = normalize(cross(abs(l.y) < .99 ? float3(0, 1, 0) : float3(1, 0, 0), l)), b = cross(l, a);
			float turn = 6.2831853 * fract(52.9829189 * fract(dot(float2(xy) + 5.588238 * fmod(sun.shape.y, 64.), float2(.06711056, .00583715))));
			float c = cos(turn), sn = sin(turn);
			float3 origin = position + (guide.plant ? 0 : .003) * guide.normal;
			float open = 0;
			// (Vogel's disc of eight, as the author's SHADE_VOGEL8: the even taps first, spread over the disc; the odd four only
			// where those disagree, in the penumbra)
			for (uint k = 0; k < 8; k++) {
				if (k == 4 && (open == 0 || open == 4)) {
					open *= 2;
					break;
				}
				uint i = k < 4 ? 2 * k : 2 * k - 7;
				float r = sqrt((float(i) + .5) / 8.), angle = float(i) * 2.3999632;
				float2 d = r * float2(cos(angle), sin(angle));
				d = float2(d.x * c - d.y * sn, d.x * sn + d.y * c);
				float3 side = radius * (d.x * a + d.y * b);
				open += giPlayerIntersect(origin + side - p.grid.xyz, l, .002, 64., player, args).hit ? 0 : 1;
			}
			seen = half(saturate((open / 8 - .5) * clamp(2 * texel / radius, 1., 3.) + .5));
		}
	}
	visibility.write(half4(seen), cell);
}
// The part of the raster's sun that the player's body blocks (gi_player_sun's visibility): the light that stays the raster's
// (all but what traced light replaces), at most the author's sun term for this surface at full strength (shadeLit2Direct's
// sun colour, terminator and exposure, on the guide's albedo), times the share blocked. Where his shadow map already shades
// the pixel, that light is small and so is what is taken.
static float3 giPlayerSunLoss(float3 color, float3 replaced, half4 material, GiGuide guide, float visibility, float exposure,
                              constant GiPixelParams &p) {
	float nl = dot(guide.normal, normalize(p.lightDir.xyz));
	float shape = guide.plant ? .3 + .5 * abs(nl) : guide.foliage ? .25 + .75 * saturate(nl) : nl > 0 ? (nl + .08) / 1.08 : 0;
	float3 full = float3(material.rgb) * p.sun.rgb * (shape * exposure);
	return min(max(color - replaced, 0.0), full) * (1 - visibility);
}
// mcopt.shade.ptgi.test.plantGround (on by default; mcgipixel.m giPixelPlantGround): with Grass and flowers off the trace
// leaves crossed plants out, and their raster light (vanilla's flood fill, which lights a bush behind a wall as brightly as
// one beside the lamp) stood out against the traced ground at night. A plant keeps its raster light only as far as the traced
// light of the ground it stands on supports it, by giFallbackKeep's rule (the fallback bodies'): raster colour kept, never
// brighter than the raster. This pass finds that ground for every texel of half the render size that holds a plant: from the
// first plant pixel of its 2x2 block (giPlantGroundGuide), down from the pixel's cell through open cells, at most three, to the
// first cell with a top (giPlantGroundTop), and reads the light cache on that top, normal up, at the cell's centre and a
// quarter block from it along x and z: five nodes (giCacheNodeLight: each claimed and listed, so the feed lights it even
// where the plant hides the ground), their samples pooled (each node's mean weighted by its samples). The cell's centre, not
// the pixel's own point: the plant takes one share however it sways or spans cells, as the raster lights it flat. The four
// beside the centre lie between the crossed quads, where the ground is seen more often than under them: the trace's own
// deposits fill them on the frame the plant comes into view. Beside a step (a block one high) with a lamp standing on it
// the plant keeps its raster light (below). Lanes of a SIMD group on one ground read it once. Writes the pooled light
// (luminance per unit albedo, before exposure) and its weight, the pooled samples over `full` (0 to 1; 0 with no ground or
// no samples yet: composition keeps the raster's light) and the ground's key, next frame's memory (below); no rays. `full`
// is five times GI_CACHE_FADED: a node unseen for two seconds keeps that many samples of its old mean, so a plant turned
// back to after that takes its old ground light whole and does not blink to its raster light while the nodes fill again.
static bool giPlantGroundTop(GiGrid cells, int side, float3 local, thread float3 &top, thread uint &key, thread int &below) {
	int3 c = int3(floor(local));
	if (any(c < 0) || any(c >= side)) return false;
	for (int k = 0; k <= 3 && c.y >= 0; k++, c.y--) {
		below = k;
		float kind = cells[giIndex(uint3(c), uint(side))].albedo.w;
		if (kind == 0) continue;
		// (a full block, a leaf, a model or body cell: a slab, farmland, a flower pot. The cell data holds no height for the
		// last, so its top is taken at the cell's; a node a sixteenth or two above a lower top is lit almost alike. A fluid or a
		// cell not loaded yet is no ground.)
		if (kind < 1 || kind > 3) return false;
		top = float3(c) + float3(.5, 1, .5);
		key = giIndex(uint3(c), uint(side)) + 1;
		return true;
	}
	return false;
}
// The light of the five nodes round a cell's top centre (the centre and a quarter block from it along x and z), each claimed
// and listed, pooled by their samples (luminance per unit albedo); samples their sum.
static float giPlantGroundPool(constant GiCacheArgs &cache, float3 top, thread float &samples) {
	const float2 around[5] = {float2(0), float2(.25, 0), float2(-.25, 0), float2(0, .25), float2(0, -.25)};
	float3 sum = 0;
	samples = 0;
	for (uint k = 0; k < 5; k++) {
		float count;
		float3 light = giCacheNodeLight(cache, top + float3(around[k].x, 0, around[k].y), float3(0, 1, 0), count);
		sum += light * count;
		samples += count;
	}
	return samples > 0 ? dot(sum / samples, GI_CACHE_LUMINANCE) : 0;
}
// The ground a plant pixel stands for. The game moves short grass and flowers up to a quarter block from their cell's centre
// and the wind sways them, so a blade may cross into the column beside, and which pixel leads a 2x2 block moves with the
// TAA's jitter: over a drop that column has no ground (the raster's light), over a trench a lower one, over a step its top.
// So the nearer column along x and the nearer along z (half a block away: the offset and the sway together reach about a
// third of a block past the edge) are candidates beside the pixel's own. A candidate needs an open cell at the pixel's
// height over its top (the pixel's own column also where the point dips into the top quarter of its ground, as short grass
// is drawn). The pixel's own column is kept unless it has no such top or a candidate's top is two or more blocks higher (a
// trench, a drop of two); a block one higher beside a plant (a low wall, a riser) leaves its upper half on its own ground.
// Without any candidate the pixel's own column is read as before.
static bool giPlantGroundPick(GiGrid cells, int side, float3 local, thread float3 &top, thread uint &key) {
	float3 bestTop = 0;
	uint bestKey = 0;
	int below = 0;
	float3 t;
	uint k = 0;
	bool own = giPlantGroundTop(cells, side, local, t, k, below), ownFirst = false;
	if (own && (below >= 1 || fract(local.y) > .75)) {
		bestTop = t;
		bestKey = k;
		ownFirst = true;
	}
	float2 f = fract(local.xz);
	float3 beside[2] = {local + float3(f.x < .5 ? -.5 : .5, 0, 0), local + float3(0, 0, f.y < .5 ? -.5 : .5)};
	for (uint i = 0; i < 2; i++) {
		if (all(beside[i] == local)) continue;
		uint other = 0;
		if (giPlantGroundTop(cells, side, beside[i], t, other, below) && below >= 1 &&
		    (bestKey == 0 || t.y >= bestTop.y + (ownFirst ? 1.5 : .5))) {
			bestTop = t;
			bestKey = other;
			ownFirst = false;
		}
	}
	if (bestKey != 0) {
		top = bestTop;
		key = bestKey;
		return true;
	}
	return own && giPlantGroundTop(cells, side, local, top, key, below);
}
kernel void gi_plant_ground(constant GiPixelParams &p [[buffer(0)]], constant float &full [[buffer(1)]],
                            device const uint *cellStorage [[buffer(2)]], constant GiCacheArgs &cache [[buffer(25)]],
                            texture2d<half> material [[texture(0)]], depth2d<float, access::read> depth [[texture(1)]],
                            texture2d<float, access::read> rasterDepth [[texture(2)]],
                            texture2d<half, access::read_write> ground [[texture(3)]], uint2 cell [[thread_position_in_grid]]) {
	if (any(cell >= uint2(ground.get_width(), ground.get_height()))) return;
	// (full is negative on frames without the memory: a new image, an emptied table, a history reset, a moved grid)
	bool remember = full > 0;
	float whole = abs(full);
	GiGrid cells = giGrid(cellStorage);
	uint2 size = uint2(depth.get_width(), depth.get_height());
	// (the block's four guides in one gather, in raster order)
	constexpr sampler nearest(filter::nearest, address::clamp_to_edge);
	half4 guides = material.gather(nearest, (float2(2 * cell) + 1) / float2(size), int2(0), component::w).wzxy;
	float3 top = 0;
	uint key = 0;
	for (uint k = 0; k < 4 && key == 0; k++) {
		uint2 xy = 2 * cell + uint2(k & 1u, k >> 1);
		float coverage;
		if (any(xy >= size) || !giPlantGroundGuide(guides[k], coverage)) continue;
		float z = depth.read(xy);
		if (!(z > 0) || abs(rasterDepth.read(xy).x - z) >= 1e-7) continue;
		giPlantGroundPick(cells, int(p.grid.w), giUnproject(float2(xy) + .5, z, p) - p.grid.xyz, top, key);
	}
	float2 result = 0;
	bool pending = key != 0;
	while (pending) {
		uint leader = simd_broadcast_first(key);
		if (key == leader) {
			float2 read = 0;
			if (simd_is_first()) {
				float samples;
				float light = giPlantGroundPool(cache, top, samples);
				if (samples > 0) read = float2(light, saturate(samples / max(whole, 1e-4)));
				// Beside a step, a block one high (a full block, a leaf, a model or body cell at the plant's height) with a placed point
				// light standing on it (the open cell over the step emits: a lantern or a torch on a pot or a block), the step's shadow
				// covers the ground at the plant's foot while the plant's top rises into the lamp's light over it, as bright as the
				// raster has it (a bush beside a pot with a lamp on it): the plant keeps its raster light whole, as a plant at block
				// light 14 or 15 does in composition. A step with nothing on it, lit or not, changes nothing (a flower beside a stone
				// block whose top a lamp elsewhere lights stays in the block's shadow); nor does a lamp hanging higher over a step, or
				// one on a block two high (limits).
				if (samples > 0) {
					int side = int(p.grid.w);
					int3 c = int3(floor(top - float3(.5, 1, .5)));
					const int2 beside[4] = {int2(1, 0), int2(-1, 0), int2(0, 1), int2(0, -1)};
					bool lit = false;
					for (uint k = 0; k < 4 && !lit; k++) {
						int3 q = c + int3(beside[k].x, 0, beside[k].y);
						if (any(q < 0) || any(q + int3(0, 2, 0) >= side)) continue;
						float k0 = cells[giIndex(uint3(q), uint(side))].albedo.w, k1 = cells[giIndex(uint3(q + int3(0, 1, 0)), uint(side))].albedo.w;
						device const GiCell &over = cells[giIndex(uint3(q + int3(0, 2, 0)), uint(side))];
						lit = k0 >= 1 && k0 <= 3 && k1 >= 1 && k1 <= 3 && over.albedo.w == 0 && any(over.emission.rgb > 0);
					}
					// (a support far over three quarters: composition keeps the raster light whole)
					if (lit) read.x = 60000;
				}
			}
			result = simd_broadcast_first(read);
			pending = false;
		}
	}
	// The memory of a ground: where this texel read the same ground last frame and its nodes now hold fewer samples than their
	// whole weight (started anew by a changed lamp within reach or an edit beside them), the missing weight takes last
	// frame's light, so the plant does not blink to its raster light for a frame. The key (the ground cell's index + 1, under
	// 96^3 + 1) is kept exactly as two halves, 10 bits in z and the rest in w, with 1024 added to w where the weight came
	// from the memory. Held a second frame in a row, the remembered weight halves: the feed's young paths at the end of the
	// frame a node starts anew give it its whole weight on the next, so a ground that still holds nothing then (a full table,
	// a feed list over its length) goes back towards its raster light, within a sixteenth of it five frames on.
	bool remembered = false;
	if (remember && key != 0 && result.y < 1) {
		half4 last = ground.read(cell);
		uint high = uint(last.w);
		float held = float(last.y) * ((high & 1024u) != 0 ? .5 : 1.0);
		if (uint(last.z) == (key & 1023u) && (high & 1023u) == (key >> 10) && held > result.y) {
			result = float2((result.x * result.y + float(last.x) * (held - result.y)) / held, held);
			remembered = true;
		}
	}
	ground.write(half4(half(min(result.x, 60000.0)), half(result.y), half(key & 1023u), half((key >> 10) + (remembered ? 1024u : 0u))), cell);
}
// The plant's colour with its replaceable raster light (ambient, fill and block light: replaced) kept as far as its ground
// supports it; its sun, its held and moving lights and its own glow are not in replaced and stay. A plant pixel at block light
// 14 or 15 (an emissive layer, a firefly bush's or an open eyeblossom's glow, which the game lights at 15; lit cave vines, or
// a plant beside a level-15 light) keeps its raster light: that light is its own, or the lamp is next to it.
static float3 giPlantGroundLight(float3 color, half4 replaced, half4 material, half4 ground, float coverage, float exposure) {
	float share = float(ground.g);
	if (!(share > 0) || replaced.a >= .9h) return color;
	const float3 luminance = float3(.2126, .7152, .0722);
	float raster = dot(max(float3(replaced.rgb), 0.0) / max(float3(material.rgb), .01), luminance);
	if (!(raster > 1e-8)) return color;
	float keep = giFallbackKeep(float(ground.r) * exposure / raster);
	return max(color - float3(replaced.rgb) * (coverage * share * (1 - keep)), 0.0);
}
fragment GiComposed gi_pixel_compose(GiFullscreen in [[stage_in]], constant GiPixelParams &p [[buffer(0)]],
                                 constant float *gpu [[buffer(1)]], device const uint *cellStorage [[buffer(2)]],
                                 device const GiFarCell *farCells [[buffer(3)]], constant GiFarParams &far [[buffer(4)]],
                                 device const uint *modelRects [[buffer(5)]],
                                 float4 baseColor [[color(0)]], texture2d<half, access::read> filtered [[texture(1)]],
                                 texture2d<half, access::read> raw [[texture(2)]],
                                 texture2d<half, access::read> material [[texture(3)]],
                                 texture2d<half, access::read> replaced [[texture(4)]],
                                 texture2d<float, access::read> rasterDepth [[texture(5)]],
                                 depth2d<float, access::read> depth [[texture(6)]],
                                 texture2d<half, access::read> guideNormal [[texture(7)]],
                                 texture2d<float, access::read> guideDepth [[texture(8)]],
                                 texture2d<half, access::read> guideAlbedo [[texture(9)]],
                                 texture2d<uint, access::read> prepared [[texture(10), function_constant(giPackedTaps)]],
                                 texture2d<half, access::read> highlights [[texture(11), function_constant(giHighlights)]],
                                 texture2d<half, access::read> upscaledLight [[texture(12), function_constant(giUpscaledOn)]],
                                 texture2d<half, access::read> playerSun [[texture(13)]],
                                 texture2d<half, access::read> plantGround [[texture(14)]],
                                 device const GiDetail *details [[buffer(6), function_constant(GI_MATERIALS)]],
                                 device const uint *texels [[buffer(7), function_constant(GI_MATERIALS)]]) {
	GiGrid cells = giGrid(cellStorage);
	uint2 xy = uint2(in.position.xy);
	float3 color = baseColor.rgb;
	half4 mat = material.read(xy);
	GiGuide guide = giUnpackGuide(mat.a);
	// The player's sun shadow in first person (gi_player_sun ran: moverBounds[77].w 1)
	if (p.moverBounds[77].w > 0 && guide.coverage > 0 && !guide.mirror) {
		float seen = float(playerSun.read(min(xy / 2, uint2(playerSun.get_width(), playerSun.get_height()) - 1)).r);
		if (seen < 1) color = max(color - giPlayerSunLoss(color, float3(replaced.read(xy).rgb), mat, guide, seen, gpu[44], p), 0.0);
	}
	float z = depth.read(xy);
	// A plant the trace leaves out (gi_plant_ground ran: moverBounds[78].w 1), faded out over the near cube's last blocks as a
	// traced receiver is (edgeFade). No other decoder reads its guide, so the rest of this pass leaves its colour as it is.
	float plantCoverage;
	if (p.moverBounds[78].w > 0 && p.settings.y == 0 && giPlantGroundGuide(mat.a, plantCoverage) && z > 0 &&
	    abs(rasterDepth.read(xy).x - z) < 1e-7) {
		float edgeFade = as_type<float>(far.info.w);
		if (edgeFade > 0) {
			float3 inner = giUnproject(float2(xy) + .5, z, p) - p.grid.xyz, edge = min(inner, p.grid.w - inner);
			plantCoverage *= smoothstep(0.0, min(edgeFade, .25 * p.grid.w), min3(edge.x, edge.y, edge.z));
		}
		uint2 at = min(xy / 2, uint2(plantGround.get_width(), plantGround.get_height()) - 1);
		color = giPlantGroundLight(color, replaced.read(xy), mat, plantGround.read(at), plantCoverage, gpu[44]);
	}
	float3 irradiance = 0, emission = 0, lampCave = 1;
	bool fallbackFace = false;
	float total = 0;
	float3 reflectanceWeight = 0;
	// MetalFX filters reflected color. A dark tap can contain neighboring
	// color, so normalize the footprint by its summed reflectance. The
	// compute and raw paths need this conditioning only near black.
	float albedoFloor = p.settings.z > .5 && p.settings.z < 1.5 && p.settings.y != 3 ? 1. : .01;
	if (guide.coverage > 0 && z > 0 && abs(rasterDepth.read(xy).x - z) < 1e-7) {
		if (guide.mirror) {
			half4 reflection = replaced.read(xy);
			float weight = guide.coverage * float(reflection.a);
			if (p.settings.y == 2) return giComposeResult(float4(mix(float3(.45,.02,.01),float3(.02,.7,.07),weight), 1), 0);
			if (p.settings.y == 1 || p.settings.y == 3) return giComposeResult(float4(max(float3(reflection.rgb)*weight, 0.0), 1), float3(mat.rgb)*weight);
			return giComposeResult(float4(clamp(color + float3(reflection.rgb)*weight, 0.0, 60000.0), baseColor.a), float3(mat.rgb)*weight);
		}
		float3 position = giUnproject(float2(xy) + .5, z, p);
		if (guide.entity || guide.plant)
			guide.coverage = float(replaced.read(xy).a);
		if (guide.far) {
			float3 at=position-far.origin.xyz, origin=at;
			uint metadata=0;
			guide.coverage *= far.info.x && giFarReceiver(at,guide.normal,far.info.x,farCells,origin,metadata) ? giFarEdgeWeight(metadata) : 0;
		}
		// mcopt.shade.ptgi.test.edgeFade (mc_gipixel_edge_fade): with nothing traced beyond the near cube, fade from the traced
		// light to the raster's over its last blocks, so its face shows no step. Set only without distant terrain; 0 is off.
		float edgeFade = as_type<float>(far.info.w);
		if (edgeFade > 0 && !guide.far) {
			float3 inner = position - p.grid.xyz, edge = min(inner, p.grid.w - inner);
			guide.coverage *= smoothstep(0.0, min(edgeFade, .25 * p.grid.w), min3(edge.x, edge.y, edge.z));
		}
		if (p.settings.y == 0 && !guide.plant && !guide.foliage && !guide.entity && !guide.far) {
			bool fluid = false, keepRaster = false;
			float3 own = giPrimaryEmission(position, guide.normal, float3(mat.rgb), float(replaced.read(xy).a), cells, p, fluid,
			                               keepRaster, GI_MATERIALS ? details : nullptr, GI_MATERIALS ? texels : nullptr);
			emission = own * gpu[44];
			// Keep animated primary lava, including on the edge of a traced wall.
			if (fluid || (giLookEmitters && keepRaster && any(own > 0))) return giComposeResult(baseColor, 0);
		}
		// A reduced ray can hit a valid surface next to a raster-only block. Check
		// that this exact receiver also belongs to the published terrain before
		// substituting traced radiance, as a full-resolution primary ray would.
		float3 local = position - p.grid.xyz;
		// (a waving leaf: the face at rest, as gi_pixel_trace takes it; the taps below compare the drawn planes)
		if (guide.foliage && !guide.far) local = giFoliageRest(local, guide.normal, cells, int(p.grid.w));
		if (!guide.entity && !guide.plant && !guide.far) lampCave = giLampCave(local, guide.normal, cells, p);
		bool reconstruct = true;
		if (!guide.entity && !guide.plant && !guide.far) {
			int3 solid = int3(floor(local - guide.normal * .03)), air = int3(floor(local + guide.normal * .03));
			int side = int(p.grid.w);
			bool inside = all(min(solid, air) >= 0) && all(max(solid, air) < side);
			bool receiver = inside && giTerrainReceiver(cells, side, guide.foliage, solid, air, true);
			// (a leaf face slid past its cube's edge: the leaf it slid out of, as gi_pixel_trace takes it)
			if (!receiver && guide.foliage) {
				float3 slid = giFoliageSlid(local, guide.normal, cells, side);
				int3 back = int3(floor(slid - guide.normal * .03)), front = int3(floor(slid + guide.normal * .03));
				if (any(slid != local) && all(min(back, front) >= 0) && all(max(back, front) < side) &&
				    giTerrainReceiver(cells, side, true, back, front, true)) {
					local = slid;
					solid = back;
					air = front;
					receiver = true;
					lampCave = giLampCave(local, guide.normal, cells, p);
				}
			}
			fallbackFace = receiver && giFallbackBody(cells[giIndex(uint3(solid), uint(side))]);
			if (any(p.screen.xy != p.screen.zw)) reconstruct = receiver && (!fallbackFace || giBodyFaces(p) != 2);
		}
		float2 q = (float2(xy) + .5) * p.screen.zw / p.screen.xy - .5, f = fract(q);
		int2 first = int2(floor(q));
		float receiverPlane = dot(position, guide.normal);
		bool grazing = p.settings.z > 1.5 && any(p.screen.xy != p.screen.zw) &&
		               !guide.entity && !guide.plant && !guide.far && abs(receiverPlane) < .25 * length(position);
		int3 voxel = int3(floor(local - .003 * guide.normal));
		uint firstFace = 0, faceCount = 0;
		if (grazing && !guide.foliage && all(voxel >= 0) && all(voxel < int(p.grid.w)) && modelRects[0] > 0) {
			device const GiCell &cell = cells[giIndex(uint3(voxel), uint(p.grid.w))];
			if (cell.albedo.w == 2 && cell.sky.z < 0) {
				firstFace = uint(-cell.sky.z - 1);
				faceCount = uint(cell.sky.w);
			}
		}
		bool narrow = grazing && (giAdaptiveFootprint(p) || faceCount > 0);
		uint receiverFace = faceCount ? giBakedFace(local, local, voxel, guide.normal, firstFace, faceCount, modelRects) : ~0u;
		float3 axisWeight = abs(position) * (1 - abs(guide.normal));
		uint shortAxis = axisWeight.x >= max(axisWeight.y, axisWeight.z) ? 0 : axisWeight.y >= axisWeight.z ? 1 : 2;
		// Thin rails and grates can fall between all four primary taps. Search
		// the next ring only after the ordinary bilinear footprint fails.
		constexpr int2 ring[] = {int2(-1,-1), int2(0,-1), int2(1,-1), int2(2,-1),
			int2(-1,0), int2(2,0), int2(-1,1), int2(2,1),
			int2(-1,2), int2(0,2), int2(1,2), int2(2,2)};
		for (int i = 0; i < (reconstruct ? 16 : 0); i++) {
			if (i == 4 && (total > 1e-6 || guide.entity || guide.far || all(p.screen.xy == p.screen.zw)))
				break;
			int2 c = first + (i < 4 ? int2(i & 1, i >> 1) : ring[i - 4]);
			if (any(c < 0) || any(c >= int2(p.screen.zw)))
				continue;
			uint2 uv = uint2(c);
			uint4 tap;
			half4 sample;
			if (giPackedTaps) {
				tap = prepared.read(uv);
				if (tap.w == giInvalidTap) continue;
			} else {
				sample = raw.read(uv);
				if (sample.a < .5h) continue;
			}
			half4 normalSample = guideNormal.read(uv);
			if (giReceiverClass(float(normalSample.w)) != (guide.plant	  ? 3.h
								   : guide.far	  ? 2.h
								   : guide.entity ? 1.h
												  : 0.h) ||
				dot(float3(normalSample.xyz), guide.normal) < .95)
				continue;
			float2 src = giObservedRaster(uv, float(normalSample.w), p);
			float3 neighbor;
			if (giPackedTaps && !guide.entity && !guide.plant) {
				if (abs(receiverPlane - as_type<float>(tap.w)) > .04) continue;
				// Only the outer ring needs the 3D position for its bridge test.
				if (i >= 4 || narrow) neighbor = giUnproject(src, guideDepth.read(uv).x, p);
			} else {
				float zSample = giPackedTaps ? as_type<float>(tap.w) : guideDepth.read(uv).x;
				neighbor = giUnproject(src, zSample, p);
				if (abs(dot(neighbor - position, guide.normal)) > .04) continue;
			}
			if (receiverFace != ~0u && !giConnectedBakedDonor(neighbor - p.grid.xyz, voxel, guide.normal,
			    receiverFace, firstFace, faceCount, cells, uint(p.grid.w), modelRects)) continue;
			if (narrow && abs(neighbor[shortAxis] - position[shortAxis]) > .125) {
				if (receiverFace == ~0u && !giContinuousCubeFace(position, neighbor, guide.normal, cells, p)) continue;
				uint2 mid = uint2((float2(xy) + .5 + src) * .5);
				GiGuide bridge = giUnpackGuide(material.read(mid).a);
				float midDepth = depth.read(mid);
				if (bridge.coverage <= 0 || bridge.entity || bridge.plant || bridge.foliage || bridge.far || bridge.mirror ||
				    dot(bridge.normal, guide.normal) < .95 || abs(rasterDepth.read(mid).x - midDepth) >= 1e-7 ||
				    abs(dot(giUnproject(float2(mid) + .5, midDepth, p) - position, guide.normal)) > .04)
					continue;
			}
			float weight;
			if (i < 4) {
				weight = ((i & 1) ? f.x : 1 - f.x) * ((i & 2) ? f.y : 1 - f.y);
			} else {
				if (giUnpackGuide(material.read(uint2(src)).a).foliage != guide.foliage)
					continue;
				// Crossing a block boundary also requires a matching visible
				// surface midway. This keeps disconnected coplanar geometry apart.
				float3 inset = p.grid.xyz + guide.normal * .002;
				if (any(floor(position - inset) != floor(neighbor - inset))) {
					uint2 mid = uint2((float2(xy) + .5 + src) * .5);
					GiGuide bridge = giUnpackGuide(material.read(mid).a);
					float midDepth = depth.read(mid);
					if (bridge.coverage <= 0 || bridge.entity || bridge.mirror || bridge.far ||
						bridge.plant != guide.plant || bridge.foliage != guide.foliage ||
						dot(bridge.normal, guide.normal) < .95 || abs(rasterDepth.read(mid).x - midDepth) >= 1e-7 ||
						abs(dot(giUnproject(float2(mid) + .5, midDepth, p) - position, guide.normal)) > .04)
						continue;
				}
				float2 delta = float2(c) - q;
				weight = 1.0 / (1.0 + dot(delta, delta));
			}
			float3 albedo, value;
			if (giPackedTaps) {
				albedo = float3(as_type<half3>(ushort3(tap.xyz)));
				value = float3(as_type<half3>(ushort3(tap.xyz >> 16)));
			} else {
				albedo = float3(guideAlbedo.read(uv).rgb);
				value = float3(p.settings.y == 3 ? sample.rgb : filtered.read(uv).rgb);
			}
			float3 channelWeight = weight / max(albedo, albedoFloor);
			irradiance += max(value, 0.0) * channelWeight;
			reflectanceWeight += albedo * channelWeight;
			total += weight;
		}
	}
	float weight = total > 1e-6 ? guide.coverage : 0;
	float3 light = irradiance / max(reflectanceWeight, max(total, 1e-6) * (1./16384.)) * float3(mat.rgb) * gpu[44];
	if (giUpscaledOn) {
		float3 upscaled = max(float3(upscaledLight.read(xy).rgb), 0.0);
		if (giUpscaled == 2) upscaled *= total / max(reflectanceWeight, max(total, 1e-6) * (1./16384.));
		light = upscaled * float3(mat.rgb) * gpu[44];
	}
	if (p.settings.y == 1 || p.settings.y == 3)
		return giComposeResult(float4(clamp(light * weight, 0.0, 60000.0), 1), light * weight);
	if (p.settings.y == 2)
		return giComposeResult(float4(mix(float3(.45, .02, .01), float3(.02, .7, .07), weight), 1), 0);
	float3 replacedLight = float3(replaced.read(xy).rgb);
	int bodyFaces = giBodyFaces(p);
	if (fallbackFace && bodyFaces != 0) {
		float keep = 1;
		// Its untraced faces (bodyFaces 1): the support of the receivers beside it on its side (giBodyNeighbour). With none,
		// the face was traced (gi_pixel_trace) and its own taps above take the rule below; with neither, the raster's light.
		bool decided = bodyFaces == 2;
		if (bodyFaces == 1) {
			const float3 luminance = float3(.2126, .7152, .0722);
			float3 position = giUnproject(float2(xy) + .5, z, p);
			float2 q = (float2(xy) + .5) * p.screen.zw / p.screen.xy;
			float footprint = giBodyFootprint(float2(xy) + .5, z, position, p);
			float traced = 0, raster = 0;
			uint found = 0;
			for (int i = 0; i < GI_BODY_TAPS; i++) {
				int2 c = giBodyTap(i, q, footprint);
				uint2 at;
				if (!giBodyNeighbour(c, position, guide.normal, material, rasterDepth, p, cells, at)) continue;
				uint2 uv = uint2(c);
				float3 value, albedo;
				if (giPackedTaps) {
					uint4 tap = prepared.read(uv);
					if (tap.w == giInvalidTap) continue;
					albedo = float3(as_type<half3>(ushort3(tap.xyz)));
					value = float3(as_type<half3>(ushort3(tap.xyz >> 16)));
				} else {
					if (raw.read(uv).a < .5h) continue;
					albedo = float3(guideAlbedo.read(uv).rgb);
					value = float3(filtered.read(uv).rgb);
				}
				found++;
				traced += dot(max(value, 0.0) / max(albedo, .01), luminance);
				raster += dot(max(float3(replaced.read(at).rgb), 0.0) / max(float3(material.read(at).rgb), .01), luminance);
				if (found == 3) break; // (enough to judge the side by; composition runs at the output's resolution)
			}
			if (found > 0) {
				decided = true;
				if (raster > 1e-8) keep = giFallbackKeep(traced * gpu[44] / raster);
			}
		}
		if (decided || total <= 1e-6) {
			if (giHighlights)
				color += float3(highlights.read(xy).rgb) * gpu[44];
			if (keep >= 1) return giComposeResult(float4(clamp(color, 0.0, 60000.0), baseColor.a), 0);
			return giComposeResult(float4(clamp(color - replacedLight * guide.coverage * (1 - keep), 0.0, 60000.0), baseColor.a), 0);
		}
	}
	light *= lampCave;
	light *= giLampTotal(light, replacedLight, float3(mat.rgb), gpu[44], p);
	if (fallbackFace) light = giFallbackSupport(light, replacedLight);
	float3 transported = (emission + light) * weight;
	// A distant lamp face can fit between all diffuse rays. The raster still
	// identifies its emission. Preserve any brighter raster lighting there.
	if (total <= 1e-6)
		transported = guide.coverage * max(emission - replacedLight, 0.);
	if (giHighlights)
		color += float3(highlights.read(xy).rgb) * gpu[44];
	return giComposeResult(float4(clamp(color + transported - replacedLight * weight, 0.0, 60000.0), baseColor.a), transported);
}
