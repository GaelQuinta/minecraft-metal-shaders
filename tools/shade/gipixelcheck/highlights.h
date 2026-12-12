// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// GI_HIGHLIGHTS_ONLY=1: the built-in surface table (ShadeGiSurfaces.java, ptgi_surface_defaults.metal) and the specular
// highlights of the test switch mcopt.shade.ptgi.test.highlights (GI_TEST_HIGHLIGHTS, ptgi_highlights.metal).
//   - The Java and Metal tables hold the same rows in the same order, and the GPU decodes every class from a block state
//     id encoded as ShadeGiSurfaces.encode does.
//   - The highlight lobe reflects at most the light it receives: its directional albedo, integrated on the GPU over the
//     hemisphere, stays at or below one and matches an independent CPU GGX quadrature.
//   - A polished floor lit by one torch, then by the sun, with a pillar shadowing each: every pixel's highlight matches a
//     CPU GGX reference (independent formulas, voxel shadow march) at three view pitches and three roughnesses; pixels in
//     shadow get none; no pixel is brighter than the light's own radiance; compose adds exactly the highlight image; a floor
//     without a surface class composes bit for bit as with the switch off.
//   - A held view under jitter repeats its highlights per jitter phase and adds no specks (speckcount.h) to the composed
//     frame against the switch off on the same seeds.
//   - The light in the hand (the moving-light ring): over a polished stone and a gold floor every pixel's highlight matches
//     a CPU reference with the raster's held-light curve; an empty hand gives none; a frame without a held light keeps its
//     highlight image bit for bit.
//   - The moon: by night its highlight on polished gold stops at the raster's cap for the moon (3 times the moonlight),
//     reaches it, and leaves every pixel below the cap bit for bit.
//   - A timing line: the GPU time of a resolve with the switch on and off (ABBA pairs; GI_HIGHLIGHT_PAIRS).
// GI_HIGHLIGHT_PNG=<prefix> writes the composed frame without and with highlights (a converged view) as PNG;
// GI_HIGHLIGHT_PNG_ONLY=1 skips the checks.
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>
#include "speckcount.h"

typedef struct {
	char name[32];
	float v[4];
} HighlightRow;

static int highlightRows(NSString *text, NSString *pattern, int nameGroup, HighlightRow *rows, int capacity) {
	NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:pattern
	                                                                    options:NSRegularExpressionAnchorsMatchLines
	                                                                      error:NULL];
	check(re != nil, "surface table pattern");
	int count = 0;
	for (NSTextCheckingResult *m in [re matchesInString:text options:0 range:NSMakeRange(0, text.length)]) {
		check(count < capacity, "surface table fits the fixture");
		NSString *name = [text substringWithRange:[m rangeAtIndex:nameGroup]];
		NSArray *parts = [[text substringWithRange:[m rangeAtIndex:3 - nameGroup]] componentsSeparatedByString:@","];
		check(parts.count == 4, "four numbers per surface row");
		snprintf(rows[count].name, sizeof rows[count].name, "%s", name.UTF8String);
		for (int k = 0; k < 4; k++)
			rows[count].v[k] = strtof([parts[k] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet].UTF8String, NULL);
		count++;
	}
	return count;
}
// ShadeGiSurfaces.encode in Java's float arithmetic.
static float highlightEncode(int id, int surface) {
	return id >= 0 && id < (1 << 17) ? (float)id + (float)surface / 128.f : (float)id;
}

enum { HIGHLIGHT_CLASSES_MAX = 64 };
static HighlightRow highlightTable[HIGHLIGHT_CLASSES_MAX];
static int highlightClassCount;
static int highlightClass(const char *name) {
	for (int i = 0; i < highlightClassCount; i++)
		if (!strcmp(highlightTable[i].name, name)) return i;
	check(0, "named surface class exists");
	return 0;
}

// With the built-in materials on (GI_ALSO=materials) the rough reflections take every opaque class at most .6 rough
// (giSurfaceReflects in ptgi_surface_defaults.metal): the highlights leave those classes to them and draw nothing there.
static bool highlightMaterialsTake(int surface) {
	return giAlso("materials") && surface != 0 && surface != 1 && surface != 2 && surface != 5 &&
	       highlightTable[surface].v[3] <= .6f;
}

static void highlightTables(id<MTLDevice> device, NSString *dir, NSString *source) {
	NSString *javaPath = [dir stringByAppendingPathComponent:@"../../../java/mcopt/metal/shade/ShadeGiSurfaces.java"];
	NSString *java = [NSString stringWithContentsOfFile:javaPath encoding:NSUTF8StringEncoding error:NULL];
	NSString *metal = [NSString stringWithContentsOfFile:[dir stringByAppendingPathComponent:@"ptgi_surface_defaults.metal"]
	                                            encoding:NSUTF8StringEncoding error:NULL];
	check(java != nil && metal != nil, "read both surface tables");
	HighlightRow javaRows[HIGHLIGHT_CLASSES_MAX], metalRows[HIGHLIGHT_CLASSES_MAX];
	int javaCount = highlightRows(java, @"^\\s*([A-Z_]+)\\(([^)]*)\\)[,;]", 1, javaRows, HIGHLIGHT_CLASSES_MAX);
	int metalCount = highlightRows(metal, @"\\{([^}]*)\\},\\s*//\\s*([A-Z_]+)", 2, metalRows, HIGHLIGHT_CLASSES_MAX);
	NSRegularExpression *declared = [NSRegularExpression regularExpressionWithPattern:@"GI_SURFACE_CLASSES = ([0-9]+);" options:0 error:NULL];
	NSTextCheckingResult *m = [declared firstMatchInString:metal options:0 range:NSMakeRange(0, metal.length)];
	check(m != nil, "GI_SURFACE_CLASSES declared");
	int classes = [[metal substringWithRange:[m rangeAtIndex:1]] intValue];
	printf("HIGHLIGHT_TABLE java=%d metal=%d declared=%d\n", javaCount, metalCount, classes);
	check(javaCount == metalCount && metalCount == classes && classes > 1 && classes < 128, "Java and Metal surface tables have the same rows");
	for (int i = 0; i < classes; i++) {
		bool same = !strcmp(javaRows[i].name, metalRows[i].name);
		for (int k = 0; k < 4; k++) same &= javaRows[i].v[k] == metalRows[i].v[k];
		if (!same)
			printf("HIGHLIGHT_TABLE row %d java %s (%g %g %g %g) metal %s (%g %g %g %g)\n", i, javaRows[i].name, javaRows[i].v[0],
			       javaRows[i].v[1], javaRows[i].v[2], javaRows[i].v[3], metalRows[i].name, metalRows[i].v[0], metalRows[i].v[1],
			       metalRows[i].v[2], metalRows[i].v[3]);
		check(same, "Java and Metal surface rows agree in name, order and value");
		check(i == 0 || (metalRows[i].v[3] > 0 && metalRows[i].v[3] <= 1 && metalRows[i].v[0] > 0 && metalRows[i].v[0] <= 1),
		      "surface F0 and roughness in range");
	}
	memcpy(highlightTable, metalRows, sizeof metalRows);
	highlightClassCount = classes;

	// Decode on the GPU what the Java side encodes: every class at small, large and boundary ids, and ids too large or
	// negative to carry one.
	NSString *kernels = @"kernel void testSurfaceDecode(device const float *ids [[buffer(0)]], device float4 *rows [[buffer(1)]],\n"
	                     "  device uint *classes [[buffer(2)]], uint i [[thread_position_in_grid]]) {\n"
	                     "  uint c = giSurfaceClass(ids[i]); classes[i] = c; rows[i] = giSurfaceDefaults(c); }\n"
	                     "kernel void testHighlightEnergy(constant float4 *cases [[buffer(0)]], device float *sums [[buffer(1)]],\n"
	                     "  uint2 gid [[thread_position_in_grid]]) {\n"
	                     "  float4 c = cases[gid.y]; float4 s = giSurfaceDefaults(uint(c.x));\n"
	                     "  float3 n = float3(0, 0, 1), l = float3(sqrt(1 - c.y * c.y), 0, c.y);\n"
	                     "  float cv = (gid.x + .5) / 1024., sv = sqrt(1 - cv * cv), sum = 0;\n"
	                     "  for (uint j = 0; j < 1024; j++) { float phi = 2 * M_PI_F * (j + .5) / 1024.;\n"
	                     "    sum += giHighlightResponse(n, float3(sv * cos(phi), sv * sin(phi), cv), l, s, c.z).x * cv; }\n"
	                     "  sums[gid.y * 1024 + gid.x] = sum; }\n";
	NSError *error = nil;
	id<MTLLibrary> lib = [device newLibraryWithSource:[source stringByAppendingString:kernels] options:nil error:&error];
	check(lib != nil, error.localizedDescription.UTF8String);
	id<MTLComputePipelineState> decode = [device newComputePipelineStateWithFunction:[[lib newFunctionWithName:@"testSurfaceDecode"] autorelease] error:&error];
	id<MTLComputePipelineState> energy = [device newComputePipelineStateWithFunction:[[lib newFunctionWithName:@"testHighlightEnergy"] autorelease] error:&error];
	check(decode && energy, "surface test kernels");
	const int idList[] = {0, 1, 2, 1000, 27000, 65535, 65536, 131071, 131072, 200000, -1};
	const int idCount = sizeof idList / sizeof *idList, count = idCount * classes;
	id<MTLBuffer> ids = [device newBufferWithLength:count * 4 options:MTLResourceStorageModeShared];
	id<MTLBuffer> rows = [device newBufferWithLength:count * 16 options:MTLResourceStorageModeShared];
	id<MTLBuffer> decoded = [device newBufferWithLength:count * 4 options:MTLResourceStorageModeShared];
	for (int i = 0; i < idCount; i++)
		for (int c = 0; c < classes; c++) ((float *)ids.contents)[i * classes + c] = highlightEncode(idList[i], c);
	const int energyCases = 5 * 3 * 2;
	id<MTLBuffer> cases = [device newBufferWithLength:energyCases * 16 options:MTLResourceStorageModeShared];
	id<MTLBuffer> sums = [device newBufferWithLength:energyCases * 1024 * 4 options:MTLResourceStorageModeShared];
	const char *energyNames[5] = {"GLAZED_TERRACOTTA", "POLISHED_STONE", "QUARTZ_BRICKS", "IRON", "GOLD"};
	const float cosines[3] = {1, .5, .1}, spreads[2] = {0, .03};
	for (int k = 0; k < energyCases; k++)
		((simd_float4 *)cases.contents)[k] = (simd_float4){highlightClass(energyNames[k / 6]), cosines[k / 2 % 3], spreads[k % 2], 0};
	id<MTLCommandQueue> queue = [device newCommandQueue];
	id<MTLCommandBuffer> cb = [queue commandBuffer];
	id<MTLComputeCommandEncoder> c = [cb computeCommandEncoder];
	[c setComputePipelineState:decode];
	[c setBuffer:ids offset:0 atIndex:0];
	[c setBuffer:rows offset:0 atIndex:1];
	[c setBuffer:decoded offset:0 atIndex:2];
	[c dispatchThreads:MTLSizeMake(count, 1, 1) threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];
	[c setComputePipelineState:energy];
	[c setBuffer:cases offset:0 atIndex:0];
	[c setBuffer:sums offset:0 atIndex:1];
	[c dispatchThreads:MTLSizeMake(1024, energyCases, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
	[c endEncoding];
	[cb commit];
	[cb waitUntilCompleted];
	check(cb.status == MTLCommandBufferStatusCompleted, "surface test kernels ran");
	int wrong = 0;
	for (int i = 0; i < idCount; i++)
		for (int k = 0; k < classes; k++) {
			int index = i * classes + k;
			bool carries = idList[i] >= 0 && idList[i] < (1 << 17);
			uint32_t want = carries ? (uint32_t)k : 0, got = ((uint32_t *)decoded.contents)[index];
			simd_float4 row = ((simd_float4 *)rows.contents)[index];
			bool same = got == want;
			for (int j = 0; j < 4; j++) same &= row[j] == metalRows[want].v[j];
			wrong += !same;
		}
	printf("HIGHLIGHT_DECODE %d ids x %d classes, %d wrong\n", idCount, classes, wrong);
	check(wrong == 0, "the GPU decodes every class Java encodes, and none from ids that cannot carry one");
	for (int k = 0; k < energyCases; k++) {
		double gpu = 0, cpu = 0;
		for (int i = 0; i < 1024; i++) gpu += ((float *)sums.contents)[k * 1024 + i];
		gpu *= 2. / (1024. * 1024.);
		const HighlightRow *row = &metalRows[highlightClass(energyNames[k / 6])];
		double alpha = fmin((double)row->v[3] * row->v[3] + spreads[k % 2], 1), a2 = alpha * alpha, f0 = row->v[0];
		double cl = cosines[k / 2 % 3], sl = sqrt(1 - cl * cl);
		for (int i = 0; i < 1024; i++) {
			double cv = (i + .5) / 1024, sv = sqrt(1 - cv * cv);
			for (int j = 0; j < 1024; j++) {
				double phi = 2 * M_PI * (j + .5) / 1024;
				double vx = sv * cos(phi), vy = sv * sin(phi), hx = vx + sl, hy = vy, hz = cv + cl;
				double hl = sqrt(hx * hx + hy * hy + hz * hz), nh = hz / hl, vh = (vx * hx + vy * hy + cv * hz) / hl;
				double D = a2 / (M_PI * pow(nh * nh * (a2 - 1) + 1, 2));
				double lv = (-1 + sqrt(1 + a2 * (1 - cv * cv) / (cv * cv))) / 2, ll = (-1 + sqrt(1 + a2 * (1 - cl * cl) / (cl * cl))) / 2;
				double F = f0 + (1 - f0) * pow(1 - vh, 5);
				cpu += M_PI * D * F / (4 * cv * cl * (1 + lv + ll)) * cv;
			}
		}
		cpu *= 2. / (1024. * 1024.);
		printf("HIGHLIGHT_ENERGY %-18s cos=%.1f spread=%.2f albedo gpu=%.5f cpu=%.5f\n", energyNames[k / 6], cl, spreads[k % 2], gpu, cpu);
		check(gpu <= 1.0 && gpu >= 0, "a highlight reflects no more light than it receives");
		check(fabs(gpu - cpu) <= .01 * cpu + 1e-4, "highlight lobe energy matches the CPU GGX quadrature");
	}
	[ids release]; [rows release]; [decoded release]; [cases release]; [sums release];
	[decode release]; [energy release]; [lib release]; [queue release];
}

// ---- the polished floor ----
typedef struct {
	simd_double3 camera; // in the traced volume
	double pitch;        // radians, looking down along -Z
	bool torch, sun;
	int floorClass, edgeClass; // the floor at x < 16 and at x >= 16
	simd_float3 sunDir, sunColor;
} HighlightView;
static const simd_double3 highlightTorch = {16.5, 10.5, 12.5};
static const double highlightTorchPower[3] = {2.0, 1.6, 1.1};

static bool highlightSolid(const GiCell *cells, int n, int x, int y, int z) {
	return x >= 0 && y >= 0 && z >= 0 && x < n && y < n && z < n && cells[giIndex(x, y, z, n)].albedo[3] == 1;
}
// First solid cell along a ray (Amanatides and Woo), within maxT. face: the guide's face code of the entered face.
static bool highlightMarch(const GiCell *cells, int n, simd_double3 o, simd_double3 d, double maxT, double *hitT, int *face) {
	int cell[3] = {(int)floor(o.x), (int)floor(o.y), (int)floor(o.z)}, step[3];
	double tMax[3], tDelta[3];
	for (int a = 0; a < 3; a++) {
		step[a] = d[a] > 0 ? 1 : -1;
		tDelta[a] = d[a] != 0 ? fabs(1 / d[a]) : INFINITY;
		tMax[a] = d[a] != 0 ? ((cell[a] + (d[a] > 0)) - o[a]) / d[a] : INFINITY;
	}
	for (;;) {
		int a = tMax[0] < tMax[1] ? (tMax[0] < tMax[2] ? 0 : 2) : (tMax[1] < tMax[2] ? 1 : 2);
		double t = tMax[a];
		if (t >= maxT) return false;
		cell[a] += step[a];
		if (cell[a] < 0 || cell[a] >= n) return false;
		tMax[a] += tDelta[a];
		if (highlightSolid(cells, n, cell[0], cell[1], cell[2])) {
			*hitT = t;
			*face = 2 * a + (step[a] > 0);
			return true;
		}
	}
}
static void highlightScene(GiCell *cells, int n, const HighlightView *v) {
	memset(cells, 0, (size_t)n * n * n * sizeof(*cells));
	for (int z = 0; z < n; z++)
		for (int y = 0; y < n; y++)
			for (int x = 0; x < n; x++) {
				GiCell *c = &cells[giIndex(x, y, z, n)];
				c->sky[0] = 1;
				bool pillar = (x == 10 && z == 14 && y <= 11) || (x == 17 && z == 16 && y <= 9);
				if (y > 7 && !pillar) continue;
				c->albedo[0] = c->albedo[1] = c->albedo[2] = (x + z) & 1 ? .45f : .55f;
				c->albedo[3] = 1;
				c->sky[1] = highlightEncode(1 + (pillar ? 2 : x >= 16), pillar ? 0 : x >= 16 ? v->edgeClass : v->floorClass);
			}
	if (v->torch) {
		GiCell *t = &cells[giIndex((int)highlightTorch.x, (int)highlightTorch.y, (int)highlightTorch.z, n)];
		for (int k = 0; k < 3; k++) t->emission[k] = (float)highlightTorchPower[k];
		t->emission[3] = 1;
	}
}
static simd_float4x4 highlightViewMatrix(double pitch) {
	float c = (float)cos(pitch), s = (float)sin(pitch);
	return (simd_float4x4){.columns = {{1, 0, 0, 0}, {0, c, s, 0}, {0, -s, c, 0}, {0, 0, 0, 1}}};
}
// giSurfaceClass on the CPU, for the reference.
static int giSurfaceClassCpu(float id) {
	if (!(id >= 0) || id >= 131072) return 0;
	int code = (int)lroundf((id - floorf(id)) * 128);
	return code < highlightClassCount ? code : 0;
}
typedef struct {
	bool valid;       // a floor or pillar face, away from block edges
	int surface;      // its class
	simd_double3 at;  // local position
	simd_double3 normal;
} HighlightPixel;
// Rasterize the scene into the guides from the camera, as the opaque pass would, and describe each pixel's receiver.
static void highlightRaster(int w, int h, const GiCell *cells, int n, const HighlightView *v, simd_float4x4 viewProj,
                            HighlightPixel *out, _Float16 *material, float *z) {
	simd_float4x4 inverse = simd_inverse(viewProj);
	memset(material, 0, (size_t)w * h * 8);
	memset(z, 0, (size_t)w * h * 4);
	for (int y = 0; y < h; y++)
		for (int x = 0; x < w; x++) {
			int i = x + y * w;
			simd_float4 q = simd_mul(inverse, (simd_float4){2 * (x + .5f) / w - 1, 2 * (y + .5f) / h - 1, 1, 1});
			simd_double3 d = simd_normalize((simd_double3){q.x / q.w, q.y / q.w, q.z / q.w});
			double t;
			int face;
			if (out) out[i] = (HighlightPixel){0};
			if (!highlightMarch(cells, n, v->camera, d, 200, &t, &face)) continue;
			simd_double3 at = v->camera + t * d, normal = 0;
			normal[face / 2] = face & 1 ? -1 : 1;
			simd_double3 rel = at - v->camera;
			simd_float4 clip = simd_mul(viewProj, (simd_float4){(float)rel.x, (float)rel.y, (float)rel.z, 1});
			z[i] = clip.z / clip.w;
			uint16_t bits = (uint16_t)(((1u + (unsigned)face) << 11) | 2047u);
			material[4 * i] = material[4 * i + 1] = material[4 * i + 2] = .5f;
			memcpy(material + 4 * i + 3, &bits, 2);
			simd_double3 inside = at - normal * .03;
			int cx = (int)floor(inside.x), cy = (int)floor(inside.y), cz = (int)floor(inside.z);
			// Away from every in-plane block edge, where the rasterized and traced receivers could differ.
			bool interior = true;
			for (int a = 0; a < 3; a++)
				if (a != face / 2) interior &= fabs(at[a] - round(at[a])) > .02;
			if (out) out[i] = (HighlightPixel){interior, giSurfaceClassCpu(cells[giIndex(cx, cy, cz, n)].sky[1]), at, normal};
		}
}
static void highlightUpload(GiPixel *s, Enc *e, id<MTLTexture> depth, id<MTLTexture> scene, const _Float16 *material, const float *z) {
	filterUpload(e, s->material, material, 8);
	filterUpload(e, s->rasterDepth, z, 4);
	filterUpload(e, depth, z, 4);
	_Float16 zero[4] = {0, 0, 0, 1};
	fill(e, scene, zero, 8);
	zero[3] = 0;
	fill(e, s->replaced, zero, 8);
}

// Pi times the GGX BRDF, written independently of the shader: Walter's D, Smith's height-correlated masking from its
// lambda form, Schlick's Fresnel.
static double highlightGgx(simd_double3 n, simd_double3 v, simd_double3 l, double f0, double alpha) {
	double nv = simd_dot(n, v), nl = simd_dot(n, l);
	if (nv <= 0 || nl <= 0) return 0;
	simd_double3 h = simd_normalize(v + l);
	double nh = simd_dot(n, h), vh = simd_dot(v, h), a2 = alpha * alpha;
	double D = a2 / (M_PI * pow(nh * nh * (a2 - 1) + 1, 2));
	double lv = (-1 + sqrt(1 + a2 * (1 - nv * nv) / (nv * nv))) / 2, ll = (-1 + sqrt(1 + a2 * (1 - nl * nl) / (nl * nl))) / 2;
	double F = f0 + (1 - f0) * pow(1 - vh, 5);
	return M_PI * D * F / ((1 + lv + ll) * 4 * nl * nv);
}
static const double highlightFloor = 1. / 4096, highlightSunRadius = .02, highlightPointRadius = .125;
static double highlightLuma(const double *c) { return .2126 * c[0] + .7152 * c[1] + .0722 * c[2]; }
// The CPU expectation for one receiver, with the shader's fade below its floor. Returns false where it is ambiguous: a
// shadow ray that changes its verdict within .01 of the receiver (a shadow edge). bound: the brightest radiance any
// of its lights has, which no highlight may exceed.
static bool highlightExpect(const GiCell *cells, int n, const HighlightView *v, const HighlightPixel *px, double out[3],
                            double *bound, bool *shadowed) {
	out[0] = out[1] = out[2] = 0;
	*bound = 0;
	*shadowed = false;
	const HighlightRow *row = &highlightTable[px->surface];
	simd_double3 origin = px->at + px->normal * .003, view = simd_normalize(v->camera - px->at);
	int axis = fabs(px->normal.x) > .5 ? 0 : fabs(px->normal.y) > .5 ? 1 : 2;
	simd_double3 a = 0, b = 0;
	a[(axis + 1) % 3] = .01;
	b[(axis + 2) % 3] = .01;
	const simd_double3 offsets[5] = {0, a, -a, b, -b};
	for (int light = 0; light < 2; light++) {
		simd_double3 l;
		double alpha, radiance[3], bright[3], t;
		int face;
		if (light == 0) {
			if (!v->sun) continue;
			l = simd_normalize((simd_double3){v->sunDir.x, v->sunDir.y, v->sunDir.z});
			double nl = simd_dot(px->normal, l);
			if (nl <= 0) continue;
			alpha = fmin(row->v[3] * row->v[3] + .5 * highlightSunRadius, 1);
			for (int c = 0; c < 3; c++) {
				radiance[c] = highlightGgx(px->normal, view, l, row->v[c], alpha) * v->sunColor[c] * nl;
				bright[c] = v->sunColor[c] / (highlightSunRadius * highlightSunRadius);
			}
		} else {
			if (!v->torch) continue;
			simd_double3 delta = highlightTorch - origin;
			double distance = simd_length(delta);
			l = delta / distance;
			double nl = simd_dot(px->normal, l);
			if (nl <= 0) continue;
			alpha = fmin(row->v[3] * row->v[3] + highlightPointRadius / (2 * distance), 1);
			for (int c = 0; c < 3; c++) {
				radiance[c] = highlightGgx(px->normal, view, l, row->v[c], alpha) * highlightTorchPower[c] * nl / fmax(distance * distance, .25);
				bright[c] = highlightTorchPower[c] / (highlightPointRadius * highlightPointRadius);
			}
		}
		double value = highlightLuma(radiance);
		double fade = fmin(fmax(value / highlightFloor - 1, 0), 1);
		if (fade <= 0) continue;
		for (int c = 0; c < 3; c++) radiance[c] *= fade;
		bool lit[5];
		for (int k = 0; k < 5; k++) {
			simd_double3 from = origin + offsets[k];
			double reach = light == 0 ? 1e9 : simd_length(highlightTorch - from) - .003;
			simd_double3 dir = light == 0 ? l : simd_normalize(highlightTorch - from);
			lit[k] = !highlightMarch(cells, n, from, dir, reach, &t, &face);
			if (lit[k] != lit[0]) return false;
		}
		for (int c = 0; c < 3; c++) *bound = fmax(*bound, bright[c]);
		if (!lit[0]) {
			*shadowed = true;
			continue;
		}
		for (int c = 0; c < 3; c++) out[c] += radiance[c];
	}
	return true;
}

// The CPU expectation for the light in the hand, a moving light of the ring at `hand` (local), as ptgi_highlights.metal
// lights a receiver from it: the GGX lobe widened by a flame's size, times the light's colour, p.moving and the ring's
// strength, the raster's held-light curve over its reach (dynlight.metal's shadeDlCurve, moving.h's expectedDlCurve),
// the cosine and the fade over the last block before its cut; then the shader's fade below its floor and the voxel march
// to the light. False where a shadow ray changes its verdict within .01 of the receiver.
static bool highlightExpectHand(const GiCell *cells, int n, const HighlightView *v, const HighlightPixel *px, simd_double3 hand,
                                const MovingTestSource *lamp, simd_float4 moving, double strength, double out[3]) {
	out[0] = out[1] = out[2] = 0;
	const HighlightRow *row = &highlightTable[px->surface];
	simd_double3 origin = px->at + px->normal * .003, view = simd_normalize(v->camera - px->at);
	simd_double3 delta = hand - origin;
	double distance = simd_length(delta), reach = lamp->position.w, cutoff = fmax(reach - 2, 0);
	if (distance >= cutoff) return true;
	simd_double3 l = delta / distance;
	double nl = simd_dot(px->normal, l);
	if (nl <= 0) return true;
	double alpha = fmin(row->v[3] * row->v[3] + highlightPointRadius / (2 * distance), 1);
	double level = fmin(fmax((reach - fmax(distance, lamp->shape.x)) / 15, 0), 1);
	double scale = strength * expectedDlCurve(level) * nl * fmin(fmax(cutoff - distance, 0), 1);
	for (int c = 0; c < 3; c++) out[c] = highlightGgx(px->normal, view, l, row->v[c], alpha) * lamp->color[c] * moving[c] * scale;
	double fade = fmin(fmax(highlightLuma(out) / highlightFloor - 1, 0), 1);
	for (int c = 0; c < 3; c++) out[c] *= fade;
	if (fade <= 0) return true;
	int axis = fabs(px->normal.x) > .5 ? 0 : fabs(px->normal.y) > .5 ? 1 : 2;
	simd_double3 a = 0, b = 0;
	a[(axis + 1) % 3] = .01;
	b[(axis + 2) % 3] = .01;
	const simd_double3 offsets[5] = {0, a, -a, b, -b};
	bool lit[5];
	for (int k = 0; k < 5; k++) {
		simd_double3 from = origin + offsets[k];
		double t;
		int face;
		lit[k] = !highlightMarch(cells, n, from, simd_normalize(hand - from), simd_length(hand - from) - .003, &t, &face);
		if (lit[k] != lit[0]) return false;
	}
	if (!lit[0]) out[0] = out[1] = out[2] = 0;
	return true;
}

static simd_float4x4 highlightProjection(int w, int h) {
	const float near = .1f, far = 100, p11 = 1.5f;
	return (simd_float4x4){.columns = {{p11 * h / w, 0, 0, 0}, {0, p11, 0, 0}, {0, 0, near / (far - near), -1}, {0, 0, near * far / (far - near), 0}}};
}
static void highlightCamera(GiPixelParams *p, const HighlightView *v, simd_float4x4 projection, simd_float4x4 previous) {
	simd_float4x4 view = highlightViewMatrix(v->pitch);
	p->view = view;
	p->projection = projection;
	p->invViewProj = simd_inverse(simd_mul(projection, view));
	p->prevViewProj = simd_mul(previous, view);
	p->grid = (simd_float4){(float)-v->camera.x, (float)-v->camera.y, (float)-v->camera.z, p->grid.w};
	p->lightDir = (simd_float4){v->sunDir.x, v->sunDir.y, v->sunDir.z, 0};
	p->sun = v->sun ? (simd_float4){v->sunColor.x, v->sunColor.y, v->sunColor.z, 0} : (simd_float4){0};
}
static void highlightPublish(GiState *g, GiCell *cells, GiParams *gp, const HighlightView *v) {
	highlightScene(cells, (int)gp->info[0], v);
	GiParams params = *gp;
	for (int k = 0; k < 3; k++) {
		params.dir[k] = v->sunDir[k];
		params.sun[k] = v->sun ? v->sunColor[k] : 0;
	}
	publish(g, cells, &params);
}
static uint64_t highlightHash(const float *v, size_t count) {
	uint64_t h = 1469598103934665603ULL;
	const unsigned char *b = (const unsigned char *)v;
	for (size_t i = 0; i < count * sizeof(float); i++) h = (h ^ b[i]) * 1099511628211ULL;
	return h;
}
static double highlightTimed(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams *p) {
	check(mc_gipixel_resolve(s, g, e, scene, depth, p) != 0, "timed highlight resolve");
	id<MTLCommandBuffer> cb = e->cmd;
	[cb commit];
	[cb waitUntilCompleted];
	check(cb.status == MTLCommandBufferStatusCompleted, "timed highlight frame");
	double ms = (cb.GPUEndTime - cb.GPUStartTime) * 1e3;
	[cb release];
	e->cmd = nil;
	return ms;
}
static int highlightCompare(const void *a, const void *b) {
	double x = *(const double *)a, y = *(const double *)b;
	return x < y ? -1 : x > y;
}
static void highlightPng(const char *path, const float *rgba, int w, int h, float exposure) {
	uint8_t *out = malloc((size_t)w * h * 4);
	for (int i = 0; i < w * h; i++) {
		size_t o = 4 * ((size_t)(h - 1 - i / w) * w + i % w);
		for (int c = 0; c < 3; c++) {
			double v = fmax(rgba[4 * i + c] * exposure, 0);
			v /= 1 + v;
			v = v <= .0031308 ? 12.92 * v : 1.055 * pow(v, 1 / 2.4) - .055;
			out[o + c] = (uint8_t)lround(fmin(v, 1) * 255);
		}
		out[o + 3] = 255;
	}
	CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
	CGContextRef context = CGBitmapContextCreate(out, w, h, 8, w * 4, space, (CGBitmapInfo)kCGImageAlphaNoneSkipLast);
	CGImageRef image = CGBitmapContextCreateImage(context);
	CGImageDestinationRef dest = CGImageDestinationCreateWithURL((CFURLRef)[NSURL fileURLWithPath:@(path)], CFSTR("public.png"), 1, NULL);
	check(dest != NULL, "highlight picture file");
	CGImageDestinationAddImage(dest, image, NULL);
	CGImageDestinationFinalize(dest);
	CFRelease(dest);
	CGImageRelease(image);
	CGContextRelease(context);
	CGColorSpaceRelease(space);
	free(out);
	printf("HIGHLIGHT_PNG %s\n", path);
}

static void highlightTest(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p,
                          GiCell *cells, GiParams *gp, NSString *dir, NSString *source) {
	const int n = (int)gp->info[0], w = s->renderW, h = s->renderH;
	check(n == 32, "highlight fixture in a 32-block scene");
	bool timing = getenv("GI_HIGHLIGHT_TIMING") != NULL;
	if (!timing) highlightTables(e->ctx->device, dir, source);
	else {
		NSString *metal = [NSString stringWithContentsOfFile:[dir stringByAppendingPathComponent:@"ptgi_surface_defaults.metal"]
		                                            encoding:NSUTF8StringEncoding error:NULL];
		highlightClassCount = highlightRows(metal, @"\\{([^}]*)\\},\\s*//\\s*([A-Z_]+)", 2, highlightTable, HIGHLIGHT_CLASSES_MAX);
	}
	const simd_float3 sunDir = simd_normalize((simd_float3){.15f, .574f, -.819f}), sunColor = {3, 2.8f, 2.5f};
	const simd_double3 camera = {16.3, 10.0, 27.4};
	simd_float4x4 projection = highlightProjection(w, h);
	HighlightPixel *px = calloc((size_t)w * h, sizeof(*px));
	_Float16 *material = malloc((size_t)w * h * 8);
	float *z = malloc((size_t)w * h * 4);
	p.settings = (simd_float4){1, 0, 0, 3};
	p.sky = (simd_float4){.05f, .06f, .08f, 0};
	p.moving = (simd_float4){0};
	p.screen = (simd_float4){w, h, 0, 0};

	if (timing) {
		// The worst ordinary case: a floor polished everywhere, sun and a torch, the whole volume in view.
		HighlightView v = {camera, .45, true, true, highlightClass("POLISHED_STONE"), highlightClass("POLISHED_STONE"), sunDir, sunColor};
		highlightPublish(g, cells, gp, &v);
		highlightCamera(&p, &v, projection, projection);
		highlightRaster(w, h, cells, n, &v, simd_mul(projection, highlightViewMatrix(v.pitch)), NULL, material, z);
		p.settings.z = 2;
		const int pairs = getenv("GI_HIGHLIGHT_PAIRS") ? atoi(getenv("GI_HIGHLIGHT_PAIRS")) : 24;
		double *on = calloc(2 * pairs, sizeof(double)), *off = calloc(2 * pairs, sizeof(double));
		int ons = 0, offs = 0;
		p.control = (simd_uint4){1, 2, 1000, 1};
		for (int f = 0; f < 32 + 4 * pairs; f++) @autoreleasepool {
			highlightUpload(s, e, depth, scene, material, z);
			p.control.z++;
			bool lit = (f & 3) == 1 || (f & 3) == 2; // ABBA
			p.control.x = 1 | (lit ? GI_TEST_HIGHLIGHTS : 0);
			double ms = highlightTimed(s, g, e, scene, depth, &p);
			p.control.w = 0;
			if (f >= 32) {
				if (lit) on[ons++] = ms;
				else off[offs++] = ms;
			}
		}
		qsort(on, ons, sizeof(double), highlightCompare);
		qsort(off, offs, sizeof(double), highlightCompare);
		printf("HIGHLIGHT_TIMING %dx%d trace %dx%d frame ms: off median %.3f (q1 %.3f q3 %.3f), on median %.3f (q1 %.3f q3 %.3f), added %.3f\n",
		       w, h, s->w, s->h, off[offs / 2], off[offs / 4], off[3 * offs / 4], on[ons / 2], on[ons / 4], on[3 * ons / 4],
		       on[ons / 2] - off[offs / 2]);
		free(on); free(off); free(px); free(material); free(z);
		return;
	}

	// GI_HIGHLIGHT_PNG_ONLY=1 makes only the pictures (at any size).
	if (!getenv("GI_HIGHLIGHT_PNG_ONLY")) {
		// 1. The floor against the CPU reference.
		const char *roughNames[3] = {"GLAZED_TERRACOTTA", "POLISHED_STONE", "CONCRETE"};
		const double pitches[3] = {.25, .45, .8};
		unsigned frame = 2000, shadowedTotal = 0;
		for (int light = 0; light < 2; light++)
			for (int r = 0; r < 5; r++)
				for (int a = 0; a < 3; a++) @autoreleasepool {
					// Rows 3 and 4 add a near mirror (the lobe widened by the source alone) and a coloured metal, at one pitch.
					if (r >= 3 && a != 1) continue;
					int surface = highlightClass(r == 3 ? "GLASS" : r == 4 ? "GOLD" : roughNames[r]);
					HighlightView v = {camera, pitches[a], light == 1, light == 0, surface, surface, sunDir, sunColor};
					highlightPublish(g, cells, gp, &v);
					highlightCamera(&p, &v, projection, projection);
					highlightRaster(w, h, cells, n, &v, simd_mul(projection, highlightViewMatrix(v.pitch)), px, material, z);
					p.control = (simd_uint4){1 | GI_TEST_HIGHLIGHTS, 1, frame++, 1};
					highlightUpload(s, e, depth, scene, material, z);
					check(mc_gipixel_resolve(s, g, e, scene, depth, &p) == 1, "highlight resolve");
					check(s->highlightsDrawn, "highlights drawn with the switch on");
					float *lit = pixels(e, s->highlights);
					unsigned compared = 0, wrong = 0, shadowed = 0, dark = 0, bright = 0;
					double worst = 0, peak = 0, ratio = 0;
					const bool handed = highlightMaterialsTake(surface);
					for (int i = 0; i < w * h; i++) {
						double want[3], bound;
						bool shadow;
						bool none = lit[4 * i] == 0 && lit[4 * i + 1] == 0 && lit[4 * i + 2] == 0;
						if (!px[i].valid || px[i].surface != surface) {
							// Pillars, block edges and sky: a pillar or the sky must have none.
							if (!none && (px[i].surface == 0)) dark++;
							continue;
						}
						if (!highlightExpect(cells, n, &v, &px[i], want, &bound, &shadow)) continue;
						if (handed) want[0] = want[1] = want[2] = 0;
						compared++;
						if (shadow && want[0] == 0 && want[1] == 0 && want[2] == 0) {
							shadowed++;
							if (!none) dark++;
						}
						for (int c = 0; c < 3; c++) {
							double got = lit[4 * i + c], error = fabs(got - want[c]);
							if (error > 2e-3 * fmax(want[c], 1) + .01 * want[c]) wrong++;
							worst = fmax(worst, error / fmax(want[c], 1e-3));
							peak = fmax(peak, got);
							if (bound > 0) ratio = fmax(ratio, got / bound);
							if (bound > 0 && got > bound) bright++;
						}
					}
					free(lit);
					printf("HIGHLIGHT %-5s %-18s pitch %.2f: %u pixels compared, %u in shadow, worst relative error %.2e, peak %.3f "
					       "(%.4f of the light's radiance), %u wrong, %u lit where none belongs, %u brighter than the light\n",
					       light ? "torch" : "sun", highlightTable[surface].name, pitches[a], compared, shadowed, worst, peak, ratio, wrong, dark, bright);
					check(compared > (unsigned)(w * h / 4), "most of the floor is compared");
					check(wrong == 0, "highlights match the CPU GGX reference");
					check(dark == 0, "no highlight in shadow, on a block without a surface class or in the sky");
					check(bright == 0, "no highlight brighter than the light's own radiance");
					if (handed) {
						printf("HIGHLIGHT_MATERIALS %s: the built-in materials reflect this class, the highlights draw none\n",
						       highlightTable[surface].name);
						check(peak == 0, "a class the built-in materials reflect has no highlight");
					} else check(peak > 0, "the view sees a highlight");
					shadowedTotal += shadowed;
				}
		check(shadowedTotal > 1000, "the pillars shadow part of the floor in view");

		// 2. Compose adds exactly the highlight image, and a floor without a class composes as with the switch off.
		for (int classed = 1; classed >= 0; classed--) @autoreleasepool {
			// (with the built-in materials on they reflect polished stone: concrete, which they leave alone, stands in)
			int surface = classed ? highlightClass("POLISHED_STONE") : 0;
			if (highlightMaterialsTake(surface)) surface = highlightClass("CONCRETE");
			HighlightView v = {camera, .45, true, true, surface, surface, sunDir, sunColor};
			highlightPublish(g, cells, gp, &v);
			highlightCamera(&p, &v, projection, projection);
			highlightRaster(w, h, cells, n, &v, simd_mul(projection, highlightViewMatrix(v.pitch)), px, material, z);
			float *frames[2], *lit = NULL;
			for (int on = 0; on < 2; on++) {
				p.control = (simd_uint4){1 | (on ? GI_TEST_HIGHLIGHTS : 0), 1, 3000, 1};
				highlightUpload(s, e, depth, scene, material, z);
				check(mc_gipixel_resolve(s, g, e, scene, depth, &p) == 1, "compose resolve");
				check(s->highlightsDrawn == (on == 1), "highlights drawn only with the switch on");
				frames[on] = pixels(e, scene);
				if (on) lit = pixels(e, s->highlights);
			}
			unsigned differ = 0, added = 0;
			for (int i = 0; i < 4 * w * h; i++) {
				differ += frames[0][i] != frames[1][i];
				if ((i & 3) != 3) {
					float expected = (float)(_Float16)(frames[0][i] + lit[i]);
					added += fabsf(frames[1][i] - expected) <= fmaxf(1e-3f * fabsf(expected), 1e-6f);
				}
			}
			if (classed) {
				printf("HIGHLIGHT_COMPOSE %u of %d channels are the frame without highlights plus the highlight image, %u changed\n",
				       added, 3 * w * h, differ);
				check(added == (unsigned)(3 * w * h) && differ > 0, "compose adds exactly the highlight image");
			} else {
				printf("HIGHLIGHT_UNCLASSED %u channels differ from the switch off\n", differ);
				check(differ == 0, "a floor without a surface class composes bit for bit as with the switch off");
			}
			free(frames[0]); free(frames[1]); free(lit);
		}

		// 3. A held view under jitter: highlights repeat per phase, and the composed frame gains no specks.
		{
			const int phases = 8, seeds = getenv("GI_HIGHLIGHT_SEEDS") ? atoi(getenv("GI_HIGHLIGHT_SEEDS")) : 3;
			const int settle = SPECK_SETTLE, window = SPECK_REFERENCE, measured = 192;
			check(seeds >= 2 && seeds <= 16, "2 to 16 highlight speck seeds");
			HighlightView v = {camera, .45, true, true, highlightClass("POLISHED_STONE"), highlightClass("GLAZED_TERRACOTTA"), sunDir, sunColor};
			// (the built-in materials reflect both: the matte classes they leave to the highlights stand in)
			if (highlightMaterialsTake(v.floorClass)) v.floorClass = highlightClass("CONCRETE");
			if (highlightMaterialsTake(v.edgeClass)) v.edgeClass = highlightClass("TERRACOTTA");
			highlightPublish(g, cells, gp, &v);
			_Float16 *phaseMaterial = malloc((size_t)phases * w * h * 8);
			float *phaseZ = malloc((size_t)phases * w * h * 4);
			simd_float4x4 jittered[8];
			for (int k = 0; k < phases; k++) {
				jittered[k] = fixtureJitteredProjection(projection, (unsigned)k, phases, w, h);
				highlightRaster(w, h, cells, n, &v, simd_mul(jittered[k], highlightViewMatrix(v.pitch)), NULL,
				                phaseMaterial + (size_t)k * w * h * 4, phaseZ + (size_t)k * w * h);
			}
			p.settings.z = 2;
			SpeckTotals totals[2][16];
			memset(totals, 0, sizeof totals);
			uint64_t hashes[3 * 8] = {0};
			for (int seed = 0; seed < seeds; seed++)
				for (int on = 0; on < 2; on++) {
					SpeckMeter meter;
					speckMeterOpen(&meter, (uint32_t)w, (uint32_t)h, phases, window);
					p.control = (simd_uint4){1 | (on ? GI_TEST_HIGHLIGHTS : 0), 2, 600000u + 10000u * seed, 1};
					for (int f = 0; f < settle + window + measured; f++) @autoreleasepool {
						int k = f % phases;
						highlightCamera(&p, &v, jittered[k], jittered[(k + phases - 1) % phases]);
						highlightUpload(s, e, depth, scene, phaseMaterial + (size_t)k * w * h * 4, phaseZ + (size_t)k * w * h);
						p.control.z++;
						check(mc_gipixel_resolve(s, g, e, scene, depth, &p) == 3, "held highlight resolve");
						p.control.w = 0;
						if (on && seed == 0 && f < 3 * phases) {
							float *lit = pixels(e, s->highlights);
							hashes[f] = highlightHash(lit, (size_t)4 * w * h);
							free(lit);
						}
						if (f < settle) continue;
						float *frame = pixels(e, scene);
						if (f < settle + window) speckMeterReference(&meter, f, frame);
						else speckMeterMeasure(&meter, f, frame, frame, &totals[on][seed]);
						free(frame);
					}
					speckMeterTotals(&meter, &totals[on][seed]);
					speckMeterClose(&meter);
				}
			unsigned repeats = 0;
			for (int f = phases; f < 3 * phases; f++) repeats += hashes[f] == hashes[f % phases];
			printf("HIGHLIGHT_HELD %u of %d later frames repeat their jitter phase's highlights bit for bit\n", repeats, 2 * phases);
			check(repeats == 2 * phases, "a held view repeats its highlights per jitter phase");
			bool failed = false;
			for (int l = 0; l < 2; l++)
				for (int k = 0; k < 2; k++) {
					double value[16], base[16], mean, difference, error;
					for (int i = 0; i < seeds; i++) {
						value[i] = k ? totals[1][i].starts[l] : totals[1][i].specks[l];
						base[i] = k ? totals[0][i].starts[l] : totals[0][i].specks[l];
					}
					speckPaired(value, base, seeds, &mean, &difference, &error);
					printf("HIGHLIGHT_SPECKS +%.0f%% %s: off %.3g on %.3g (%+.3g ±%.2g)\n", 100 * speckLevels[l], k ? "starts/s" : "on screen",
					       mean - difference, mean, difference, error);
					failed |= speckFails(l, k, mean, difference, error);
				}
			check(!failed, "highlights add no specks to a held view");
			free(phaseMaterial);
			free(phaseZ);
		}

		// 4. The light in the hand: a moving light of the ring at the eye (DynLights' camera light: reach 14, core 1.5),
		// over a polished stone and a gold floor at the steep pitch. Every pixel's highlight matches the CPU reference, the
		// floor shows one, and an empty hand (no ring, p.moving.w 0, as the game sends it) gives none. A frame without a held
		// light is the one before this light existed: a sun-and-torch view with a ring that holds no light near the scene
		// gives the same highlight image bit for bit as with no ring (its hash printed, to compare between versions).
		{
			if (!testMoving) testMoving = [e->ctx->device newBufferWithLength:sizeof(MovingTestFrame) options:MTLResourceStorageModeShared];
			check(testMoving != nil, "allocate the moving-light ring");
			MovingTestFrame *ring = testMoving.contents;
			memset(ring, 0, sizeof(*ring));
			ring->grid = (simd_float4){-64, -48, -64, .125};
			ring->params.y = 1;
			MovingTestSource *lamp = &ring->lights[0];
			*lamp = (MovingTestSource){.position = {0, 0, 0, 14}, .color = {1, .9f, .75f, 1}, .shape = {1.5f, 1, 0, 0}, .volume = {0, 0, 0, -1}};
			const simd_float4 movingColour = {2.4f, 1.2f, .48f, 1};
			p.settings.z = 0; // (the jitter case above left the compute filter on)
			const char *handNames[2] = {"POLISHED_STONE", "GOLD"};
			for (int r = 0; r < 2; r++) @autoreleasepool {
				int surface = highlightClass(handNames[r]);
				if (highlightMaterialsTake(surface)) surface = highlightClass("CONCRETE");
				HighlightView v = {camera, .8, false, false, surface, surface, sunDir, sunColor};
				highlightPublish(g, cells, gp, &v);
				highlightCamera(&p, &v, projection, projection);
				highlightRaster(w, h, cells, n, &v, simd_mul(projection, highlightViewMatrix(v.pitch)), px, material, z);
				float *images[2];
				for (int held = 1; held >= 0; held--) {
					movingMask(ring, held, 0);
					p.moving = held ? movingColour : (simd_float4){0};
					p.control = (simd_uint4){1 | GI_TEST_HIGHLIGHTS, 1, 4000u + (unsigned)r, 1};
					highlightUpload(s, e, depth, scene, material, z);
					check(mc_gipixel_resolve(s, g, e, scene, depth, &p) == 1, "held-light highlight resolve");
					check(s->highlightsDrawn, "highlights drawn with the switch on");
					images[held] = pixels(e, s->highlights);
				}
				unsigned compared = 0, wrong = 0, shown = 0, stray = 0, empty = 0;
				double worst = 0, peak = 0, wantPeak = 0;
				for (int i = 0; i < w * h; i++) {
					const float *lit = images[1] + 4 * i;
					for (int c = 0; c < 3; c++) empty += images[0][4 * i + c] != 0;
					bool none = lit[0] == 0 && lit[1] == 0 && lit[2] == 0;
					if (!px[i].valid || px[i].surface != surface) {
						if (!none && px[i].surface == 0) stray++;
						continue;
					}
					double want[3];
					if (!highlightExpectHand(cells, n, &v, &px[i], v.camera, lamp, movingColour, ring->params.y, want)) continue;
					compared++;
					shown += !none;
					for (int c = 0; c < 3; c++) {
						double got = lit[c], error = fabs(got - want[c]);
						if (error > 2e-3 * fmax(want[c], 1) + .01 * want[c]) wrong++;
						worst = fmax(worst, error / fmax(want[c], 1e-3));
						peak = fmax(peak, got);
						wantPeak = fmax(wantPeak, want[c]);
					}
				}
				free(images[0]);
				free(images[1]);
				printf("HIGHLIGHT_HAND %-18s pitch 0.80: %u pixels compared, %u with a highlight, peak %.4f (reference %.4f), worst relative "
				       "error %.2e, %u wrong, %u lit where none belongs; empty hand: %u channels lit\n",
				       highlightTable[surface].name, compared, shown, peak, wantPeak, worst, wrong, stray, empty);
				check(compared > (unsigned)(w * h / 4), "most of the floor is compared under the held light");
				check(wrong == 0, "the held light's highlight matches the CPU reference");
				check(stray == 0, "no held-light highlight on a block without a surface class or in the sky");
				check(empty == 0, "an empty hand gives no highlight");
				if (!highlightMaterialsTake(highlightClass(handNames[r]))) check(peak > 0 && shown > 100, "the held light shows a highlight on the floor");
			}
			// Without a held light: the ring present but empty near the scene against no ring, under the sun and a torch.
			HighlightView v = {camera, .45, true, true, highlightClass("POLISHED_STONE"), highlightClass("GLAZED_TERRACOTTA"), sunDir, sunColor};
			if (highlightMaterialsTake(v.floorClass)) v.floorClass = highlightClass("CONCRETE");
			if (highlightMaterialsTake(v.edgeClass)) v.edgeClass = highlightClass("TERRACOTTA");
			highlightPublish(g, cells, gp, &v);
			highlightCamera(&p, &v, projection, projection);
			highlightRaster(w, h, cells, n, &v, simd_mul(projection, highlightViewMatrix(v.pitch)), NULL, material, z);
			uint64_t hashes[2];
			for (int ringOn = 0; ringOn < 2; ringOn++) {
				movingMask(ring, 0, 0);
				p.moving = ringOn ? movingColour : (simd_float4){0};
				p.control = (simd_uint4){1 | GI_TEST_HIGHLIGHTS, 1, 4100, 1};
				highlightUpload(s, e, depth, scene, material, z);
				check(mc_gipixel_resolve(s, g, e, scene, depth, &p) == 1, "highlight resolve without a held light");
				float *lit = pixels(e, s->highlights);
				hashes[ringOn] = highlightHash(lit, (size_t)4 * w * h);
				free(lit);
			}
			printf("HIGHLIGHT_NO_HAND sun and torch: highlight image hash %016llx without a ring, %016llx with an empty one\n",
			       (unsigned long long)hashes[0], (unsigned long long)hashes[1]);
			check(hashes[0] == hashes[1], "a frame without a held light keeps its highlights bit for bit");
			p.moving = (simd_float4){0};
		}

		// 5. The moon: by night its highlight stops where the raster's moon highlight stops (moverBounds[50].w is 1 + that cap,
		// in times the moonlight; mcopt.shade.wetMoon, 3 at a full moon). A polished gold floor at night under a moon 60
		// degrees up in front of a camera looking 46 degrees down: the moon's mirror point lies just below the middle of the
		// view, as on the gold floor under the moon south of the zenith in the game, and the uncapped highlight is many
		// times the moonlight there. With the cap no channel exceeds 3 times the moonlight, the cap is reached, and every
		// pixel the cap does not touch keeps its value bit for bit. By day (0) nothing changes: parts 1 to 4 run with 0.
		@autoreleasepool {
			const simd_float3 moonDir = simd_normalize((simd_float3){0, .866f, -.5f}), moonColor = {.06f, .065f, .08f};
			const double cap = 3;
			int surface = highlightClass("GOLD");
			bool smooth = !highlightMaterialsTake(surface);
			if (!smooth) surface = highlightClass("CONCRETE");
			HighlightView v = {camera, .8, false, true, surface, surface, moonDir, moonColor};
			highlightPublish(g, cells, gp, &v);
			highlightCamera(&p, &v, projection, projection);
			highlightRaster(w, h, cells, n, &v, simd_mul(projection, highlightViewMatrix(v.pitch)), px, material, z);
			float *images[2];
			for (int capped = 0; capped < 2; capped++) {
				p.moverBounds[50].w = capped ? (float)(1 + cap) : 0;
				p.control = (simd_uint4){1 | GI_TEST_HIGHLIGHTS, 1, 4200, 1};
				highlightUpload(s, e, depth, scene, material, z);
				check(mc_gipixel_resolve(s, g, e, scene, depth, &p) == 1, "moonlit highlight resolve");
				images[capped] = pixels(e, s->highlights);
			}
			p.moverBounds[50].w = 0;
			unsigned over = 0, bright = 0, kept = 0, changed = 0, centre = 0;
			double before = 0, after = 0;
			for (int i = 0; i < w * h; i++) {
				if (!px[i].valid || px[i].surface != surface) continue;
				const float *u = images[0] + 4 * i, *c = images[1] + 4 * i;
				double peak = 0;
				for (int k = 0; k < 3; k++) {
					peak = fmax(peak, u[k] / moonColor[k]);
					over += u[k] > cap * moonColor[k] * 1.002;
					bright += c[k] > cap * moonColor[k] * 1.002 + 1e-7;
					before = fmax(before, u[k] / moonColor[k]);
					after = fmax(after, c[k] / moonColor[k]);
				}
				if (peak < cap * .99) {
					bool same = u[0] == c[0] && u[1] == c[1] && u[2] == c[2];
					kept += same;
					changed += !same;
				}
				// the brightest pixel's place: the mirror point in the middle third of the view, just below its centre
				if (peak == before && peak > 0) centre = (unsigned)i;
			}
			int cx = (int)(centre % (unsigned)w), cy = (int)(centre / (unsigned)w);
			printf("HIGHLIGHT_MOON %-18s pitch 0.80: peak %.2f times the moonlight uncapped, %.2f capped at %.0f; %u channels over the cap "
			       "before, %u after; %u pixels under the cap kept, %u changed; brightest pixel at (%d, %d) of %dx%d\n",
			       highlightTable[surface].name, before, after, cap, over, bright, kept, changed, cx, cy, w, h);
			free(images[0]);
			free(images[1]);
			check(bright == 0, "the moon's highlight stops at the raster's cap");
			check(changed == 0 && kept > (unsigned)(w * h / 8), "pixels under the cap keep the moon's highlight bit for bit");
			if (smooth) {
				check(over > 100, "uncapped, the moon's highlight on polished gold is several times the moonlight");
				check(after > cap * .9, "capped, the moon's highlight still reaches the cap");
				check(cx > w / 3 && cx < 2 * w / 3, "the moon's mirror point lies in the middle of the view, across");
			}
		}

	}

	// 6. Pictures: a converged view without and with highlights, at noon and by torchlight.
	const char *prefix = getenv("GI_HIGHLIGHT_PNG");
	for (int night = 0; prefix && night < 2; night++) @autoreleasepool {
		HighlightView v = {camera, .45, night == 1, night == 0, highlightClass("POLISHED_STONE"), highlightClass("CONCRETE"), sunDir, sunColor};
		highlightPublish(g, cells, gp, &v);
		highlightCamera(&p, &v, projection, projection);
		highlightRaster(w, h, cells, n, &v, simd_mul(projection, highlightViewMatrix(v.pitch)), NULL, material, z);
		p.settings.z = 2;
		p.sky = night ? (simd_float4){.004f, .005f, .012f, 0} : (simd_float4){.3f, .35f, .45f, 0};
		for (int on = 0; on < 2; on++) {
			p.control = (simd_uint4){1 | (on ? GI_TEST_HIGHLIGHTS : 0), 2, 900000u + 1000u * night, 1};
			for (int f = 0; f < 96; f++) {
				highlightUpload(s, e, depth, scene, material, z);
				p.control.z++;
				check(mc_gipixel_resolve(s, g, e, scene, depth, &p) == 3, "picture resolve");
				p.control.w = 0;
			}
			float *frame = pixels(e, scene);
			char path[1024];
			snprintf(path, sizeof path, "%s-%s-%s.png", prefix, night ? "torch" : "sun", on ? "on" : "off");
			highlightPng(path, frame, w, h, night ? 2.f : .5f);
			free(frame);
		}
	}
	free(px);
	free(material);
	free(z);
}
