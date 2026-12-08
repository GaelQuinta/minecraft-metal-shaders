// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// GI_SHAFTS_ONLY: light shafts with traced visibility (mcopt.shade.ptgi.test.shafts; mcgishafts.h, ptgi_shafts.metal). The
// mod's volumetric light draws the shafts; the GI module only traces the sun's visibility into a volume over the near
// scene, which the volumetric light's march reads in place of its shadow map inside it (vl.metal, vlTracedShadow).
//
// Checks:
// (a) a closed dark room (interior x 6-26, y 8-16, z 8-28 in the 32-block scene) with a 4x4 hole in its roof: every
//     volume texel is the CPU's answer, a shadow ray walked through the cells (texels whose answer changes within .03 of
//     the texel centre, and texels inside solid cells, left out): 1 where the sun reaches, exactly 0 where it is blocked;
// (b) open air (a floor and nothing above it): every air texel is exactly 1, so the march sees what the shadow map shows
//     there, and through vl.metal's own helper, compiled from vl.metal as the GI module builds it, a march of every pixel
//     of a view with the author's step placement returns the shadow map's visibility (the open-air match); in the room it
//     differs only where the visibility does;
// (c) the helper itself: inside the volume the traced value (trilinear), outside it the shadow map's, a fade between;
// (d) a recentre (the scene moved one 16-block section with its world corner): the first frame after it is the new scene's answer;
// (e) a held view: the same volume frame after frame; (f) switched off: no volume kept or offered, and the composed frame
//     is the one composed with it on (the GI frame does not depend on the switch);
// (g) indoors (vl.metal vlTracedIndoor, mcopt.shade.ptgi.test.shafts.indoor): a room lit by a low sun through a window in
//     its wall, the author's haze and mist at their own densities and phase for that hour, his march's step placement. With
//     indoor 0, or with the air's sun already open (open air), it adds exactly nothing; with indoor 1 in a dark room the
//     beam is there and never brighter than his haze would scatter in the open at that place. Prints the beam's radiance
//     against the sunlit floor patch's, toward the window and from the side.
// GI_SHAFTS_COST (with GI_SHAFTS_ONLY): the shaft stage and the GI total, switch off against on, in ABBA blocks.
#include <float.h>

enum { SH_X0 = 6, SH_X1 = 26, SH_Y0 = 8, SH_Y1 = 16, SH_Z0 = 8, SH_Z1 = 28, SH_H0 = 14, SH_H1 = 18 };
static double shLight[3] = {.3, .9, -.3}; // normalized below; the window case points it at a low sun for its reference

// kind 0 the room with its hole, 1 the room closed, 2 open air above a floor at y 0-7, 3 the room with a window in its -x
// wall. shift moves the contents along x.
static void shScene(GiCell *cells, int n, int kind, int shift) {
	memset(cells, 0, (size_t)n * n * n * sizeof(*cells));
	for (int z = 0; z < n; z++)
		for (int y = 0; y < n; y++)
			for (int x = 0; x < n; x++) {
				GiCell *c = cells + giIndex(x, y, z, n);
				int xs = x - shift;
				bool solid;
				if (kind == 2) solid = y <= 7;
				else if (kind == 3) { // the room with its roof closed and a 3-high, 4-wide window in its -x wall
					bool inside = x >= SH_X0 && x < SH_X1 && y >= SH_Y0 && y < SH_Y1 && z >= SH_Z0 && z < SH_Z1;
					bool shell = x >= SH_X0 - 1 && x <= SH_X1 && y >= SH_Y0 - 1 && y <= SH_Y1 && z >= SH_Z0 - 1 && z <= SH_Z1;
					bool window = x == SH_X0 - 1 && y >= 10 && y < 13 && z >= 15 && z < 19;
					solid = shell && !inside && !window;
				} else {
					bool inside = xs >= SH_X0 && xs < SH_X1 && y >= SH_Y0 && y < SH_Y1 && z >= SH_Z0 && z < SH_Z1;
					bool shell = xs >= SH_X0 - 1 && xs <= SH_X1 && y >= SH_Y0 - 1 && y <= SH_Y1 && z >= SH_Z0 - 1 && z <= SH_Z1;
					bool opening = kind == 0 && y == SH_Y1 && xs >= SH_H0 && xs < SH_H1 && z >= SH_H0 && z < SH_H1;
					solid = shell && !inside && !opening;
				}
				if (solid) {
					c->albedo[0] = .55f;
					c->albedo[1] = .5f;
					c->albedo[2] = .45f;
					c->albedo[3] = 1;
				} else {
					c->sky[0] = 1;
				}
			}
}
static void shLightDir(double l[3]) {
	double len = sqrt(shLight[0] * shLight[0] + shLight[1] * shLight[1] + shLight[2] * shLight[2]);
	for (int k = 0; k < 3; k++) l[k] = shLight[k] / len;
}
static bool shSolid(const GiCell *cells, int n, const double q[3]) {
	int c[3];
	for (int k = 0; k < 3; k++) {
		c[k] = (int)floor(q[k]);
		if (c[k] < 0 || c[k] >= n) return false;
	}
	return cells[giIndex(c[0], c[1], c[2], n)].albedo[3] == 1;
}
// Whether a ray from o along d meets an opaque cell inside the grid (Amanatides-Woo in double).
static bool shBlocked(const GiCell *cells, int n, const double o[3], const double d[3]) {
	int c[3], step[3];
	double tNext[3], tDelta[3];
	for (int k = 0; k < 3; k++) {
		c[k] = (int)floor(o[k]);
		step[k] = d[k] > 0 ? 1 : -1;
		double boundary = d[k] > 0 ? c[k] + 1 : c[k];
		tNext[k] = fabs(d[k]) < 1e-12 ? DBL_MAX : (boundary - o[k]) / d[k];
		tDelta[k] = fabs(d[k]) < 1e-12 ? DBL_MAX : 1 / fabs(d[k]);
	}
	for (int i = 0; i < 4 * n; i++) {
		if (c[0] < 0 || c[1] < 0 || c[2] < 0 || c[0] >= n || c[1] >= n || c[2] >= n) return false;
		if (cells[giIndex(c[0], c[1], c[2], n)].albedo[3] == 1) return true;
		int axis = tNext[0] < tNext[1] ? (tNext[0] < tNext[2] ? 0 : 2) : (tNext[1] < tNext[2] ? 1 : 2);
		tNext[axis] += tDelta[axis];
		c[axis] += step[axis];
	}
	return false;
}
// The CPU's answer at a grid-local point: 1 lit, 0 blocked, -1 left out (solid, or the answer changes within .03).
static int shExpected(const GiCell *cells, int n, const double q[3]) {
	double l[3];
	shLightDir(l);
	int seen = -1;
	for (int j = 0; j < 7; j++) {
		double o[3] = {q[0], q[1], q[2]};
		if (j) o[(j - 1) / 2] += (j & 1) ? .03 : -.03;
		if (shSolid(cells, n, o)) return -1;
		int v = shBlocked(cells, n, o, l) ? 0 : 1;
		if (seen >= 0 && v != seen) return -1;
		seen = v;
	}
	return seen;
}
// The volume, read back as bytes (x fastest).
static uint8_t *shVolume(Enc *enc, id<MTLTexture> t) {
	size_t n = t.width, bytes = n * n * n;
	id<MTLBuffer> b = [enc->ctx->device newBufferWithLength:bytes options:MTLResourceStorageModeShared];
	id<MTLBlitCommandEncoder> c = [mc_frame_cmd(enc) blitCommandEncoder];
	[c copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(n, n, n)
	          toBuffer:b destinationOffset:0 destinationBytesPerRow:n destinationBytesPerImage:n * n];
	[c endEncoding];
	finish(enc);
	uint8_t *v = malloc(bytes);
	memcpy(v, b.contents, bytes);
	[b release];
	return v;
}
static uint64_t shHash(const void *v, size_t bytes) {
	uint64_t h = 1469598103934665603ull;
	const uint8_t *b = v;
	for (size_t i = 0; i < bytes; i++) h = (h ^ b[i]) * 1099511628211ull;
	return h;
}
// Compares the volume with the CPU's answer; returns the share that matches and prints a line.
static double shCompare(const GiCell *cells, int n, const uint8_t *vol, int texels, int perBlock, const char *label, int *litOut,
                        int *darkOut) {
	int judged = 0, matched = 0, lit = 0, dark = 0, shown = 0;
	for (int z = 0; z < texels; z++)
		for (int y = 0; y < texels; y++)
			for (int x = 0; x < texels; x++) {
				double q[3] = {(x + .5) / perBlock, (y + .5) / perBlock, (z + .5) / perBlock};
				int e = shExpected(cells, n, q);
				if (e < 0) continue;
				judged++;
				uint8_t g = vol[((size_t)z * texels + y) * texels + x];
				bool ok = e ? g == 255 : g == 0;
				matched += ok;
				lit += e == 1;
				dark += e == 0;
				if (!ok && shown++ < 4) fprintf(stderr, "SHAFTS %s texel %d,%d,%d gpu %d expected %d\n", label, x, y, z, g, e * 255);
			}
	printf("SHAFTS %s: %d of %d judged texels match (%d lit, %d blocked)\n", label, matched, judged, lit, dark);
	if (litOut) *litOut = lit;
	if (darkOut) *darkOut = dark;
	return judged ? (double)matched / judged : 0;
}
// vl.metal's helper as the GI module compiles it (the volumetric light's prelude, then MCOPT_GI in front of vl.metal), and a
// probe kernel: per pixel of a view from the camera, the visibility the air-mode march would integrate with the author's
// step placement (quadratic, dt-weighted as his haze sums), from the traced helper and from a shadow map that shows
// everything lit (v = 1); out: rgb the traced mean, a the shadow map's mean. And single points for (c).
static const char *shProbeSource =
	"kernel void sh_probe_march(texture3d<half> traced [[texture(3)]], constant VlParams &p [[buffer(0)]],\n"
	"                           constant float4x4 &invViewProj [[buffer(1)]], texture2d<float, access::write> out [[texture(0)]],\n"
	"                           uint2 xy [[thread_position_in_grid]]) {\n"
	"	if (any(xy >= uint2(out.get_width(), out.get_height()))) return;\n"
	"	float2 ndc = (float2(xy) + .5) / float2(out.get_width(), out.get_height()) * 2 - 1;\n"
	"	float4 a = invViewProj * float4(ndc, .5, 1), e = invViewProj[2];\n"
	"	float3 eye = e.xyz / e.w, dir = normalize(a.xyz / a.w - eye);\n"
	"	const int na = 24; const float D = 14;\n" // (the room's depth ahead of the eye)
	"	float tracedSum = 0, mapSum = 0, prevB = 0;\n"
	"	for (int i = 0; i < na; i++) {\n"
	"		float u1 = float(i + 1) / na, u = (float(i) + .5) / na, b1 = D * u1 * u1, t = D * u * u, dt = b1 - prevB;\n"
	"		prevB = b1;\n"
	"		float in;\n"
	"		tracedSum += vlTracedShadow(1.0, eye + dir * t, traced, p, in) * dt;\n"
	"		mapSum += 1.0 * dt;\n"
	"	}\n"
	"	out.write(float4(tracedSum / D, tracedSum / D, tracedSum / D, mapSum / D), xy);\n"
	"}\n"
	"struct ShProbeMedium { float4 haze, mist, bases, sun, light; };\n"
	"// haze: rgb extinction at its base (1/block), w scale height; mist: x extinction at its base, y scale height, z albedo,\n"
	"// w glow; bases: x haze base, y mist base (camera-relative y), z airSun, w indoor; sun: rgb sunColor, w march length;\n"
	"// light: xyz toward the light. Out: x the indoor term's luminance, y his haze's sun in the open with this visibility,\n"
	"// z what his gate lets through (airSun of it), w the indoor term's largest channel over the open level's.\n"
	"kernel void sh_probe_indoor(texture3d<half> traced [[texture(3)]], constant VlParams &p [[buffer(0)]],\n"
	"                            constant float4x4 &invViewProj [[buffer(1)]], constant ShProbeMedium &m [[buffer(2)]],\n"
	"                            texture2d<float, access::write> out [[texture(0)]], uint2 xy [[thread_position_in_grid]]) {\n"
	"	if (any(xy >= uint2(out.get_width(), out.get_height()))) return;\n"
	"	float2 ndc = (float2(xy) + .5) / float2(out.get_width(), out.get_height()) * 2 - 1;\n"
	"	float4 a = invViewProj * float4(ndc, .5, 1), e = invViewProj[2];\n"
	"	float3 eye = e.xyz / e.w, dir = normalize(a.xyz / a.w - eye);\n"
	"	const int na = 48; float D = m.sun.w;\n"
	"	float3 sigR = m.haze.rgb; float lumR = dot(sigR, float3(0.2126, 0.7152, 0.0722));\n"
	"	float trans = 1, prevB = 0, hazeLit = 0, mistLit = 0, hazeIn = 0, mistIn = 0;\n"
	"	for (int i = 0; i < na; i++) {\n"
	"		float u1 = float(i + 1) / na, u = (float(i) + .5) / na, b1 = D * u1 * u1, t = D * u * u, dt = b1 - prevB;\n"
	"		prevB = b1;\n"
	"		float y = eye.y + dir.y * t;\n"
	"		float fR = exp2(-max(y - m.bases.x, 0.0) * 1.442695 / m.haze.w);\n"
	"		float dM = m.mist.x * exp2(-max(y - m.bases.y, 0.0) * 1.442695 / m.mist.y);\n"
	"		float midT = exp2(-0.7213475 * (lumR * fR + dM) * dt);\n"
	"		float in, v = vlTracedShadow(1.0, eye + dir * t, traced, p, in);\n"
	"		float seg = trans * midT * dt;\n"
	"		hazeLit += v * fR * seg; mistLit += v * dM * seg;\n"
	"		hazeIn += in * v * fR * seg; mistIn += in * v * dM * seg;\n"
	"		trans *= midT * midT;\n"
	"	}\n"
	"	float mu = dot(dir, m.light.xyz);\n"
	"	float phR = 0.0596831 * (1.0 + mu * mu);\n"
	"	float phM = 0.8 * shadeHG(mu, SHADE_HAZE_MIE_G) + 0.2 * shadeHG(mu, -0.2);\n"
	"	float alM = m.mist.z, mistK = phM * m.mist.w * alM / (1.0 - 0.5 * alM);\n"
	"	float3 indoor = vlTracedIndoor(m.bases.z, m.bases.w, m.sun.rgb, hazeIn * sigR, mistIn, phR, mistK);\n"
	"	float3 open = m.sun.rgb * 3.14159265 * (hazeLit * sigR * (phR * 2.0) + mistLit * mistK);\n"
	"	float3 over = indoor / max(open, 1e-12);\n"
	"	float3 w = float3(0.2126, 0.7152, 0.0722);\n"
	"	out.write(float4(dot(indoor, w), dot(open, w), m.bases.z * dot(open, w), max(over.x, max(over.y, over.z))), xy);\n"
	"}\n"
	"kernel void sh_probe_points(texture3d<half> traced [[texture(3)]], constant VlParams &p [[buffer(0)]],\n"
	"                            device const float4 *points [[buffer(1)]], device float *out [[buffer(2)]], uint i [[thread_position_in_grid]]) {\n"
	"	float in;\n"
	"	out[i] = vlTracedShadow(points[i].w, points[i].xyz, traced, p, in);\n"
	"}\n";
static id<MTLLibrary> shProbeLibrary(id<MTLDevice> device, const char *dir) {
	NSString *base = [NSString stringWithUTF8String:dir];
	NSMutableString *src = [NSMutableString stringWithString:@"#define MCOPT_SHADE\n#define SHADE_HAZE_MIE_G 0.5\n"]; // (ShadeMsl's default)
	for (NSString *f in @[@"shade_look.metal", @"shade_common.metal", @"shade_clouds.metal", @"shade_m2.metal", @"shade_dims.metal",
	                      @"shade_dynlight.metal"]) {
		NSString *part = [NSString stringWithContentsOfFile:[base stringByAppendingPathComponent:f] encoding:NSUTF8StringEncoding error:NULL];
		check(part != nil, "read the volumetric light's prelude");
		[src appendString:part];
		[src appendString:@"\n"];
	}
	[src appendString:@"#define MCOPT_GI\n"]; // as ShadePixelGi hands it over: in front of vl.metal only
	NSString *vl = [NSString stringWithContentsOfFile:[base stringByAppendingPathComponent:@"vl.metal"] encoding:NSUTF8StringEncoding error:NULL];
	check(vl != nil, "read vl.metal");
	[src appendString:vl];
	[src appendString:[NSString stringWithUTF8String:shProbeSource]];
	MTLCompileOptions *o = [[MTLCompileOptions new] autorelease];
	o.languageVersion = MTLLanguageVersion3_0;
	NSError *e = nil;
	id<MTLLibrary> lib = [device newLibraryWithSource:src options:o error:&e];
	if (!lib) fprintf(stderr, "SHAFTS volumetric light source: %s\n", e.localizedDescription.UTF8String);
	check(lib != nil, "vl.metal compiles with MCOPT_GI as the GI module builds it");
	// and the march pipelines the GI module hands to mcvl.m
	for (int airFar = 0; airFar < 2; airFar++) {
		MTLFunctionConstantValues *fc = [[MTLFunctionConstantValues new] autorelease];
		bool yes = true;
		[fc setConstantValue:&yes type:MTLDataTypeBool atIndex:0];
		if (airFar) {
			[fc setConstantValue:&yes type:MTLDataTypeBool atIndex:1];
			[fc setConstantValue:&yes type:MTLDataTypeBool atIndex:2];
		}
		check([[lib newFunctionWithName:@"vl_march" constantValues:fc error:&e] autorelease] != nil, "the traced march specializes");
	}
	return lib;
}
// VlParams with the traced float4 after it (136 floats): x indoor, yzw the volume's corner (camera-relative).
static void shVlParams(float params[136], const GiPixelParams *p, int origin, float indoor) {
	memset(params, 0, 136 * sizeof(float));
	params[132] = indoor;
	for (int k = 0; k < 3; k++) params[133 + k] = p->grid[k] + origin;
}
static void shProbeMarch(Enc *enc, id<MTLLibrary> lib, id<MTLTexture> volume, const GiPixelParams *p, int origin, int w, int h,
                         float **out) {
	id<MTLDevice> device = enc->ctx->device;
	id<MTLComputePipelineState> k = [device newComputePipelineStateWithFunction:[[lib newFunctionWithName:@"sh_probe_march"] autorelease] error:NULL];
	check(k != nil, "probe pipeline");
	MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float width:w height:h mipmapped:NO];
	d.usage = MTLTextureUsageShaderWrite;
	d.storageMode = MTLStorageModeShared;
	id<MTLTexture> t = [device newTextureWithDescriptor:d];
	float params[136];
	shVlParams(params, p, origin, 1);
	id<MTLComputeCommandEncoder> c = [mc_frame_cmd(enc) computeCommandEncoder];
	[c setComputePipelineState:k];
	[c setTexture:volume atIndex:3];
	[c setTexture:t atIndex:0];
	[c setBytes:params length:sizeof params atIndex:0];
	[c setBytes:&p->invViewProj length:sizeof(p->invViewProj) atIndex:1];
	[c dispatchThreads:MTLSizeMake(w, h, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
	[c endEncoding];
	finish(enc);
	*out = malloc((size_t)w * h * 4 * sizeof(float));
	[t getBytes:*out bytesPerRow:w * 16 fromRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0];
	[t release];
	[k release];
}
static simd_float4x4 shView(float pitch, float yaw) {
	float a = pitch * (float)M_PI / 180, c = cosf(a), s = sinf(a);
	simd_float4x4 x = {.columns = {{1, 0, 0, 0}, {0, c, s, 0}, {0, -s, c, 0}, {0, 0, 0, 1}}};
	float b = yaw * (float)M_PI / 180, cy = cosf(b), sy = sinf(b);
	simd_float4x4 y = {.columns = {{cy, 0, -sy, 0}, {0, 1, 0, 0}, {sy, 0, cy, 0}, {0, 0, 0, 1}}};
	return simd_mul(x, y);
}
// Publishes cells as the scene whose corner is at world x = originX (a multiple of 16), sections at their world coordinates.
static void shPublishAt(GiState *g, const GiCell *cells, GiParams *gp, int originX) {
	int n = gp->info[0];
	gp->worldOrigin[0] = originX;
	GiCell *section = malloc(4096 * sizeof(*section));
	for (int z = 0; z < n; z += 16)
		for (int y = 0; y < n; y += 16)
			for (int x = 0; x < n; x += 16) {
				for (int dz = 0; dz < 16; dz++)
					for (int dy = 0; dy < 16; dy++)
						memcpy(section + giIndex(0, dy, dz, 16), cells + giIndex(x, y + dy, z + dz, n), 16 * sizeof(*section));
				check(mc_gi_chunk_put_models(g, (originX + x) / 16, y / 16, z / 16, section, NULL, 0, NULL, 0) > 0, "section upload");
			}
	free(section);
	check(mc_gi_chunks_submit(g, gp) == 1, "build the moved scene");
	int status = 0;
	for (int i = 0; i < 10000 && status == 0; i++) {
		status = mc_gi_poll_publish(g, 1);
		if (!status) usleep(1000);
	}
	check(status == 1, "moved scene publication");
}
static void shResolveFrame(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams *p, uint32_t frame,
                           bool reset) {
	_Float16 base[4] = {.5, .5, .5, 1};
	fill(enc, scene, base, 8);
	p->control.z = frame;
	p->control.w = reset;
	check(mc_gipixel_resolve(s, g, enc, scene, depth, p) >= 1, "resolve with the shafts");
	finish(enc);
}
static void shaftsTest(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                       GiCell *cells, GiParams *gp, const char *dir) {
	int n = gp->info[0], w = (int)scene.width, h = (int)scene.height;
	check(n == 32, "the shaft fixture uses the 32-block scene");
	p.grid = (simd_float4){-16, -12, -24, n}; // the eye at grid-local (16, 12, 24), inside the room
	p.settings = (simd_float4){1, 0, 0, 0};
	p.control = (simd_uint4){1, 1, 0, 1};
	double l[3];
	shLightDir(l);
	p.lightDir = (simd_float4){(float)l[0], (float)l[1], (float)l[2], 0};
	p.sun = (simd_float4){3, 3, 3, 0};
	p.sky = (simd_float4){0};
	simd_float4x4 view = shView(-4, 0), viewProj = simd_mul(p.projection, view);
	p.view = view;
	p.invViewProj = simd_inverse(viewProj);
	p.prevViewProj = viewProj;
	const int perBlock = 2, texels = n * perBlock, origin = 0; // a 32-block grid: the volume covers all of it
	id<MTLLibrary> lib = shProbeLibrary(enc->ctx->device, dir);
	// (f, first half) the composed frame with the switch off
	shScene(cells, n, 0, 0);
	publish(g, cells, gp);
	mc_gipixel_shafts(s, 0, 1);
	shResolveFrame(s, g, enc, scene, depth, &p, 100, true);
	float *offFrame = pixels(enc, scene);
	uint64_t offHash = shHash(offFrame, (size_t)w * h * 16);
	check(s->shaftVolume == nil && currentShaftVolume == nil, "switched off, no volume is kept or offered");
	// (a) the room with its hole
	mc_gipixel_shafts(s, 1, 1);
	shResolveFrame(s, g, enc, scene, depth, &p, 100, true);
	float *onFrame = pixels(enc, scene);
	uint64_t onHash = shHash(onFrame, (size_t)w * h * 16);
	check(s->shaftVolume != nil && (int)s->shaftVolume.width == texels, "the volume covers the near grid at two texels a block");
	check(currentShaftVolume == s->shaftVolume, "the resolve offers this frame's volume to the volumetric light");
	float corner[3];
	id<MTLRenderPipelineState> none = nil;
	check(mc_gipixel_vl_traced(0, &none, corner) == nil, "without the volumetric light's march compiled, nothing is offered");
	uint8_t *room = shVolume(enc, s->shaftVolume);
	int lit = 0, dark = 0;
	double share = shCompare(cells, n, room, texels, perBlock, "room with a roof hole", &lit, &dark);
	check(share >= .999 && lit > 1000 && dark > 10000, "the traced visibility is the CPU's: lit through the hole, 0 where blocked");
	printf("SHAFTS switch: composed frame off %016llx, on %016llx\n", offHash, onHash);
	check(offHash == onHash, "the GI frame does not depend on the switch");
	// (e) a held view: the same volume after every slice has been refreshed twice
	uint64_t first = shHash(room, (size_t)texels * texels * texels);
	int same = 0;
	for (int f = 1; f <= 2 * GI_SHAFT_SLICES; f++) {
		shResolveFrame(s, g, enc, scene, depth, &p, 100 + f, false);
		if (f % GI_SHAFT_SLICES) continue;
		uint8_t *v = shVolume(enc, s->shaftVolume);
		same += shHash(v, (size_t)texels * texels * texels) == first;
		free(v);
	}
	printf("SHAFTS held view: %d of 2 full refresh cycles give the same volume\n", same);
	check(same == 2, "a held view's volume does not change");
	// (b) open air: every air texel lit, and the march of every pixel sees the shadow map's visibility
	float *probe = NULL;
	shProbeMarch(enc, lib, s->shaftVolume, &p, origin, 120, 75, &probe);
	double roomMean = 0;
	for (int i = 0; i < 120 * 75; i++) roomMean += probe[4 * i] / probe[4 * i + 3] / (120 * 75);
	free(probe);
	shScene(cells, n, 2, 0);
	publish(g, cells, gp);
	simd_float4x4 up = shView(-15, 30);
	GiPixelParams open = p;
	open.view = up;
	open.invViewProj = simd_inverse(simd_mul(p.projection, up));
	shResolveFrame(s, g, enc, scene, depth, &open, 200, true);
	uint8_t *air = shVolume(enc, s->shaftVolume);
	share = shCompare(cells, n, air, texels, perBlock, "open air", &lit, &dark);
	check(share >= .999 && dark == 0 && lit > 100000, "in open air every texel is lit, as the shadow map shows");
	shProbeMarch(enc, lib, s->shaftVolume, &open, origin, 120, 75, &probe);
	double worst = 0, mean = 0;
	for (int i = 0; i < 120 * 75; i++) {
		double ratio = probe[4 * i] / probe[4 * i + 3];
		worst = fmax(worst, fabs(ratio - 1));
		mean += ratio / (120 * 75);
	}
	free(probe);
	printf("SHAFTS open-air match: the march's visibility with the traced volume over the shadow map's, mean %.5f, worst pixel "
	       "%.2e off; in the room with its hole, mean %.4f\n", mean, worst, roomMean);
	check(worst < .01, "in open air the traced march matches the volumetric light alone within 1% at every pixel");
	check(roomMean < .5, "in the closed room the traced march sees the shadows the hole leaves");
	// (c) the helper: inside the traced value, outside the shadow map's, a fade in the last two blocks
	{
		id<MTLComputePipelineState> k = [enc->ctx->device newComputePipelineStateWithFunction:[[lib newFunctionWithName:@"sh_probe_points"] autorelease] error:NULL];
		shScene(cells, n, 0, 0);
		publish(g, cells, gp);
		shResolveFrame(s, g, enc, scene, depth, &p, 300, true);
		free(room);
		room = shVolume(enc, s->shaftVolume);
		enum { POINTS = 4 };
		// grid-local: lit air under the hole's column, blocked air in the room's corner, outside the volume, near a face
		const float local[POINTS][4] = {{15.25f, 15.25f, 15.25f, .3f}, {7.25f, 9.25f, 26.25f, .3f}, {40, 10, 10, .3f}, {.75f, 20.25f, 10.25f, .3f}};
		simd_float4 pts[POINTS];
		for (int i = 0; i < POINTS; i++) pts[i] = (simd_float4){local[i][0] + p.grid.x, local[i][1] + p.grid.y, local[i][2] + p.grid.z, local[i][3]};
		id<MTLBuffer> in = [enc->ctx->device newBufferWithBytes:pts length:sizeof pts options:MTLResourceStorageModeShared];
		id<MTLBuffer> out = [enc->ctx->device newBufferWithLength:POINTS * 4 options:MTLResourceStorageModeShared];
		float params[136];
		shVlParams(params, &p, origin, 1);
		id<MTLComputeCommandEncoder> c = [mc_frame_cmd(enc) computeCommandEncoder];
		[c setComputePipelineState:k];
		[c setTexture:s->shaftVolume atIndex:3];
		[c setBytes:params length:sizeof params atIndex:0];
		[c setBuffer:in offset:0 atIndex:1];
		[c setBuffer:out offset:0 atIndex:2];
		[c dispatchThreads:MTLSizeMake(POINTS, 1, 1) threadsPerThreadgroup:MTLSizeMake(POINTS, 1, 1)];
		[c endEncoding];
		finish(enc);
		const float *v = out.contents;
		// (the first two sit on texel centres: the trilinear value is the texel's)
		uint8_t a = room[((size_t)30 * texels + 30) * texels + 30], b = room[((size_t)52 * texels + 18) * texels + 14];
		// the face point: .75 block in from the -x face (texel 1's centre), so the fade takes .375 of the traced value
		double edge = .625 * .3 + .375 * (room[((size_t)20 * texels + 40) * texels + 1] / 255.0);
		printf("SHAFTS helper: lit %.4f (texel %d), blocked %.4f (texel %d), outside %.4f (shadow map .3), near a face %.4f (expected %.4f)\n",
		       v[0], a, v[1], b, v[2], v[3], edge);
		check(fabs(v[0] - a / 255.0) < 2e-3 && fabs(v[1] - b / 255.0) < 2e-3 && a == 255 && b == 0, "inside the volume the march takes the traced value");
		check(fabs(v[2] - .3) < 1e-6, "outside the volume it keeps the shadow map's");
		check(fabs(v[3] - edge) < 5e-3, "near the volume's faces it fades to the shadow map's");
		[in release];
		[out release];
		[k release];
	}
	// (g) indoors: the window room under a low sun (10 degrees), the author's haze and mist for that hour (ShadeLook: haze
	// HAZE_SIGMA x 1; mist 2.9e-3 x 0.35 per block at its base, between the 5 and 12 degree keyframes; albedo .9, no evening
	// glow at 10 degrees), the camera 7 blocks above the mist's base (sea + 4) and 16 below the haze's (sea + 16).
	{
		shScene(cells, n, 3, 0);
		publish(g, cells, gp);
		GiPixelParams win = p;
		double wl[3] = {-.97, .174, .17}, len = sqrt(wl[0] * wl[0] + wl[1] * wl[1] + wl[2] * wl[2]);
		for (int k = 0; k < 3; k++) wl[k] /= len;
		win.lightDir = (simd_float4){(float)wl[0], (float)wl[1], (float)wl[2], 0};
		const double highSun[3] = {shLight[0], shLight[1], shLight[2]};
		for (int k = 0; k < 3; k++) shLight[k] = wl[k];
		win.grid = (simd_float4){-23, -11.5f, -17, n}; // the eye at grid-local (23, 11.5, 17), by the far wall
		struct { simd_float4 haze, mist, bases, sun, light; } medium = {
			{.22e-3f * .4f, .48e-3f * .4f, 1e-3f * .4f, 48}, {2.9e-3f * .35f, 10, .9f, 1}, {9 - .5f, -3 - .5f, 0, 1},
			{1, .78f, .55f, 18}, {(float)wl[0], (float)wl[1], (float)wl[2], 0}};
		id<MTLComputePipelineState> k = [enc->ctx->device newComputePipelineStateWithFunction:[[lib newFunctionWithName:@"sh_probe_indoor"] autorelease] error:NULL];
		check(k != nil, "indoor probe pipeline");
		const int pw = 160, ph = 100;
		MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float width:pw height:ph mipmapped:NO];
		d.usage = MTLTextureUsageShaderWrite;
		d.storageMode = MTLStorageModeShared;
		id<MTLTexture> t = [enc->ctx->device newTextureWithDescriptor:d];
		float *img = malloc((size_t)pw * ph * 16);
		// views: toward the window (yaw -90 looks along -x) and across the beam from the side (yaw 0, along -z)
		const float yaws[2] = {-90, 0};
		double towardBeam = 0, sideBeam = 0;
		for (int view = 0; view < 2; view++) {
			simd_float4x4 vv = shView(-6, yaws[view]);
			win.view = vv;
			win.invViewProj = simd_inverse(simd_mul(p.projection, vv));
			shResolveFrame(s, g, enc, scene, depth, &win, 600 + view, true);
			if (view == 0) {
				uint8_t *vol = shVolume(enc, s->shaftVolume);
				share = shCompare(cells, n, vol, texels, perBlock, "window room, low sun", &lit, &dark);
				check(share >= .999 && lit > 100 && dark > 10000, "the window room's visibility is the CPU's");
				free(vol);
			}
			// airSun 0 (a dark room), indoor 0 and 1; then airSun 1 (open air), indoor 1
			const float cases[3][2] = {{0, 0}, {0, 1}, {1, 1}};
			for (int c = 0; c < 3; c++) {
				medium.bases.z = cases[c][0];
				medium.bases.w = cases[c][1];
				float params[136];
				shVlParams(params, &win, origin, cases[c][1]);
				id<MTLComputeCommandEncoder> e = [mc_frame_cmd(enc) computeCommandEncoder];
				[e setComputePipelineState:k];
				[e setTexture:s->shaftVolume atIndex:3];
				[e setTexture:t atIndex:0];
				[e setBytes:params length:sizeof params atIndex:0];
				[e setBytes:&win.invViewProj length:sizeof(win.invViewProj) atIndex:1];
				[e setBytes:&medium length:sizeof medium atIndex:2];
				[e dispatchThreads:MTLSizeMake(pw, ph, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
				[e endEncoding];
				finish(enc);
				[t getBytes:img bytesPerRow:pw * 16 fromRegion:MTLRegionMake2D(0, 0, pw, ph) mipmapLevel:0];
				double peak = 0, over = 0, nonzero = 0;
				for (int i = 0; i < pw * ph; i++) {
					peak = fmax(peak, img[4 * i]);
					over = fmax(over, img[4 * i + 3]);
					nonzero += img[4 * i] != 0;
				}
				if (c == 0) check(nonzero == 0, "indoor 0 adds exactly nothing: the author's gate");
				if (c == 2) check(nonzero == 0, "where the air's sun is already open (open air), the indoor term adds exactly nothing");
				if (c == 1) {
					check(peak > 0 && over <= 1 + 1e-4, "indoors the beam is there and never brighter than his haze in the open");
					if (view == 0) towardBeam = peak;
					else sideBeam = peak;
				}
			}
		}
		// the sunlit floor patch: albedo x sun irradiance x cos / pi, with irradiance pi x sunColor (luminance)
		double sunLuma = .2126 * 1 + .7152 * .78f + .0722 * .55f, albedo = .2126 * .55 + .7152 * .5 + .0722 * .45;
		double floorPatch = albedo * sunLuma * wl[1];
		printf("SHAFTS indoors at 10 degrees: beam radiance toward the window %.4f, from the side %.4f, the sunlit floor patch %.4f "
		       "(beam %.1f%% and %.1f%% of the patch); indoor 0 and open air add nothing\n",
		       towardBeam, sideBeam, floorPatch, 100 * towardBeam / floorPatch, 100 * sideBeam / floorPatch);
		free(img);
		for (int k = 0; k < 3; k++) shLight[k] = highSun[k];
		[t release];
		[k release];
	}
	// (d) a recentre: the scene moves one section (16 blocks) with its world corner; the first frame after it is the new scene's answer
	shScene(cells, n, 0, -16);
	shPublishAt(g, cells, gp, 16);
	shResolveFrame(s, g, enc, scene, depth, &p, 400, false);
	uint8_t *moved = shVolume(enc, s->shaftVolume);
	share = shCompare(cells, n, moved, texels, perBlock, "first frame after a recentre", NULL, NULL);
	check(share >= .999, "a recentre refills the whole volume at once");
	gp->worldOrigin[0] = 0;
	free(moved);
	// (f) switched off: nothing kept or offered
	mc_gipixel_shafts(s, 0, 1);
	shResolveFrame(s, g, enc, scene, depth, &p, 500, false);
	check(s->shaftVolume == nil && currentShaftVolume == nil, "switched off again, no volume is kept or offered");
	free(room);
	free(air);
	free(offFrame);
	free(onFrame);
	[lib release];
	printf("PASS light shafts: traced visibility against the CPU, open-air match, helper, recentre, held view, switch off\n");
}

// GI_SHAFTS_COST: GPU time of the shaft stage (the volume's slices) and of the whole GI resolve, switch off against on in
// ABBA blocks over the room, each frame read alone from the in-game readout.
static int shCompareFloat(const void *a, const void *b) {
	float x = *(const float *)a, y = *(const float *)b;
	return x < y ? -1 : x > y;
}
static void shQuartiles(float *v, int n, float out[3]) {
	qsort(v, n, sizeof(float), shCompareFloat);
	out[0] = v[n / 4];
	out[1] = v[n / 2];
	out[2] = v[3 * n / 4];
}
static void shaftsCost(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                       GiCell *cells, GiParams *gp) {
	int n = gp->info[0];
	p.grid = (simd_float4){-16, -12, -24, n};
	p.settings.y = 0;
	p.control = (simd_uint4){1, 2, 0, 1};
	double l[3];
	shLightDir(l);
	p.lightDir = (simd_float4){(float)l[0], (float)l[1], (float)l[2], 0};
	p.sun = (simd_float4){3, 3, 3, 0};
	p.sky = (simd_float4){.2f, .28f, .4f, 0};
	shScene(cells, n, 0, 0);
	publish(g, cells, gp);
	mc_gi_timing_enable(1);
	for (int on = 0; on < 2; on++) {
		mc_gipixel_shafts(s, on, 1);
		for (int i = 0; i < 8; i++) shResolveFrame(s, g, enc, scene, depth, &p, p.control.z + 1, i == 0);
	}
	usleep(30000);
	const int blocks = 8, frames = 24;
	float *stage = calloc(blocks * frames, sizeof(float)), *total[2];
	for (int k = 0; k < 2; k++) total[k] = calloc(blocks * frames, sizeof(float));
	int count[2] = {0}, stages = 0;
	for (int b = 0; b < blocks; b++) {
		int on = b % 4 == 1 || b % 4 == 2; // A B B A
		mc_gipixel_shafts(s, on, 1);
		for (int i = 0; i < frames; i++) {
			mc_gi_timing_enable(0);
			mc_gi_timing_enable(1);
			shResolveFrame(s, g, enc, scene, depth, &p, p.control.z + 1, false);
			float v[GI_TIMING_VALUES];
			check(readTimes(v) > 0, "a timed frame reports its stage times");
			if (i < 4) continue; // (the first frame after the switch fills the whole volume)
			total[on][count[on]++] = v[GI_TIMING_TOTAL];
			if (on) stage[stages++] = v[GI_TIMING_SHAFTS];
			else check(v[GI_TIMING_SHAFTS] == 0, "no shaft stage while the switch is off");
		}
	}
	mc_gi_timing_enable(0);
	mc_gipixel_shafts(s, 0, 1);
	float q[3], g0[3], g1[3];
	shQuartiles(stage, stages, q);
	shQuartiles(total[0], count[0], g0);
	shQuartiles(total[1], count[1], g1);
	printf("SHAFTS_COST %d-block grid, volume %d^3 texels, one eighth refreshed a frame, %d frames per state in ABBA blocks\n", n,
	       MIN(n, GI_SHAFT_VOLUME_BLOCKS) * GI_SHAFT_TEXELS_PER_BLOCK, count[1]);
	printf("SHAFTS_COST shaft stage median %.3f ms (quartiles %.3f-%.3f)\n", q[1], q[0], q[2]);
	printf("SHAFTS_COST GI total off %.3f (%.3f-%.3f), on %.3f (%.3f-%.3f) ms\n", g0[1], g0[0], g0[2], g1[1], g1[0], g1[2]);
	free(stage);
	for (int k = 0; k < 2; k++) free(total[k]);
}
