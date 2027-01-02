// Copyright 2026 mcopt-shade contributors. Licensed under the Apache License, Version 2.0.
// Probe lighting bench (issue #200): run.sh says what it answers and how to read it. Usage: probebench probebench.metal [rounds]
// Three parts, all on blocks this file makes up itself (no game, no world file):
//   - checks (OK lines): the GPU's walk through the block bitmap finds what a plain C walk finds, a closed room gets no
//     light and open ground gets the whole sky's;
//   - timings (GPU lines): what the probes' rays cost, by how many, how far they go and what they do where they land;
//   - leaks (LEAK lines): how much light a surface inside a room with one-block walls reads from a grid of probes, against
//     what reaches it, by the probes' spacing and by how the surface picks its probes.
#import <Metal/Metal.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define W 128
typedef struct { float origin[4]; unsigned grid[4]; float sun[4]; unsigned mode[4]; } Params;
typedef struct { float x, y, z; } V3;

static id<MTLDevice> dev;
static id<MTLCommandQueue> queue;
static id<MTLComputePipelineState> tracePso, gatherPso;
static id<MTLBuffer> occBuf, colBuf, placeBuf, rayBuf, cubeBuf;
static unsigned *occ;
static unsigned short *col;
static int failed;
static const float SUN[3] = {0.39f, 0.78f, 0.49f}; // normalised in main

static void say(int ok, const char *what) {
	printf("%s %s\n", ok ? "OK  " : "FAIL", what);
	if (!ok) failed++;
}

// ---- the blocks ----
static int inside(int x, int y, int z) { return x >= 0 && y >= 0 && z >= 0 && x < W && y < W && z < W; }
static int solid(int x, int y, int z) {
	unsigned slot = (((unsigned) (y >> 4) & 7u) << 6) | (((unsigned) (z >> 4) & 7u) << 3) | ((unsigned) (x >> 4) & 7u);
	unsigned idx = ((unsigned) (y & 15) << 8) | ((unsigned) (z & 15) << 4) | (unsigned) (x & 15);
	return (occ[(slot << 7) | (idx >> 5)] >> (idx & 31u)) & 1u;
}
static unsigned short rgb565(float r, float g, float b) {
	return (unsigned short) (((unsigned) (r * 31.0f + 0.5f) << 11) | ((unsigned) (g * 63.0f + 0.5f) << 5) | (unsigned) (b * 31.0f + 0.5f));
}
static void put(int x, int y, int z, int on, unsigned short c) {
	if (!inside(x, y, z)) return;
	unsigned slot = (((unsigned) (y >> 4) & 7u) << 6) | (((unsigned) (z >> 4) & 7u) << 3) | ((unsigned) (x >> 4) & 7u);
	unsigned idx = ((unsigned) (y & 15) << 8) | ((unsigned) (z & 15) << 4) | (unsigned) (x & 15);
	unsigned *w = &occ[(slot << 7) | (idx >> 5)];
	if (on) *w |= 1u << (idx & 31u); else *w &= ~(1u << (idx & 31u));
	col[((unsigned) y << 14) | ((unsigned) z << 7) | (unsigned) x] = c;
}
static unsigned hash(unsigned x, unsigned y, unsigned z) {
	unsigned h = x * 0x8da6b343u ^ y * 0xd8163841u ^ z * 0xcb1ab31fu;
	h ^= h >> 15; h *= 0x2c1b3c6du; h ^= h >> 12; h *= 0x297a2d39u; h ^= h >> 15;
	return h;
}
static float lattice(int x, int y, int z) { return (float) (hash((unsigned) x, (unsigned) y, (unsigned) z) & 0xffffffu) / 16777215.0f; }
static float smooth(float t) { return t * t * (3.0f - 2.0f * t); }
static float noise3(float x, float y, float z) {
	int xi = (int) floorf(x), yi = (int) floorf(y), zi = (int) floorf(z);
	float fx = smooth(x - (float) xi), fy = smooth(y - (float) yi), fz = smooth(z - (float) zi), v = 0.0f;
	for (int c = 0; c < 8; c++)
		v += lattice(xi + (c & 1), yi + ((c >> 1) & 1), zi + (c >> 2)) * ((c & 1) ? fx : 1.0f - fx) * ((c & 2) ? fy : 1.0f - fy) * ((c & 4) ? fz : 1.0f - fz);
	return v;
}
static int height(int x, int z) {
	float n = 0.6f * noise3((float) x / 48.0f, 7.3f, (float) z / 48.0f) + 0.3f * noise3((float) x / 19.0f, 3.1f, (float) z / 19.0f)
		+ 0.1f * noise3((float) x / 7.0f, 1.7f, (float) z / 7.0f);
	return 70 + (int) (n * 28.0f); // 70 to 98: room below for a grid of probes that is all underground
}
static void clearBlocks(void) {
	memset(occ, 0, (size_t) W * W * W / 8);
	memset(col, 0, (size_t) W * W * W * 2);
}
// Hills over caves, with tree trunks (leaves count as open in the mod's bitmap, so they are left out).
static void hills(void) {
	clearBlocks();
	unsigned short grass = rgb565(0.36f, 0.55f, 0.22f), dirt = rgb565(0.45f, 0.32f, 0.22f), stone = rgb565(0.45f, 0.45f, 0.45f),
		wood = rgb565(0.40f, 0.30f, 0.18f);
	for (int z = 0; z < W; z++) for (int x = 0; x < W; x++) {
		int h = height(x, z);
		for (int y = 0; y < h; y++) {
			int cave = 0;
			if (y > 4 && y < h - 3) {
				float a = noise3((float) x / 15.0f, (float) y / 10.0f, (float) z / 15.0f);
				float b = noise3((float) x / 26.0f + 40.0f, (float) y / 17.0f, (float) z / 26.0f + 40.0f);
				cave = fabsf(a - 0.5f) < 0.04f || b > 0.68f;
			}
			if (!cave) put(x, y, z, 1, y == h - 1 ? grass : y >= h - 4 ? dirt : stone);
		}
		if (hash((unsigned) x, 99u, (unsigned) z) % 53u == 0u) for (int y = h; y < h + 5; y++) put(x, y, z, 1, wood);
	}
}
// Flat ground with one room on it: inner space 7 x 5 x 7, walls and roof one block thick. door: a gap 1 wide, 2 high; roof 0: none.
#define RX 56
#define RZ 56
#define GROUND 48
static void room(int door, int roof) {
	clearBlocks();
	unsigned short grass = rgb565(0.36f, 0.55f, 0.22f), planks = rgb565(0.62f, 0.50f, 0.30f);
	for (int z = 0; z < W; z++) for (int x = 0; x < W; x++) for (int y = 0; y < GROUND; y++) put(x, y, z, 1, grass);
	for (int y = GROUND; y <= GROUND + 5; y++) for (int z = RZ; z <= RZ + 8; z++) for (int x = RX; x <= RX + 8; x++) {
		int wall = x == RX || x == RX + 8 || z == RZ || z == RZ + 8;
		if (y == GROUND + 5 ? roof : wall) put(x, y, z, 1, planks);
	}
	if (door) for (int y = GROUND; y < GROUND + 2; y++) put(RX, y, RZ + 4, 0, 0);
}

// ---- the same walk in C (probebench.metal pbWalk) ----
typedef struct { int cell[3]; float n[3]; float t; int steps; } Hit;
static Hit walk(V3 from, V3 dir, float reach) {
	Hit h = {{0, 0, 0}, {0, 0, 0}, -1.0f, 0};
	float f[3] = {from.x, from.y, from.z}, d[3] = {dir.x, dir.y, dir.z}, tMax[3], tDelta[3];
	int cell[3], stp[3];
	for (int a = 0; a < 3; a++) {
		cell[a] = (int) floorf(f[a]);
		stp[a] = d[a] > 0.0f ? 1 : d[a] < 0.0f ? -1 : 0;
		float inv = 1.0f / fmaxf(fabsf(d[a]), 1e-6f);
		float next = d[a] < 0.0f ? f[a] - (float) cell[a] : (float) cell[a] + 1.0f - f[a];
		tMax[a] = stp[a] == 0 ? 1e30f : next * inv;
		tDelta[a] = stp[a] == 0 ? 1e30f : inv;
	}
	int i = 0;
	for (; i < 3 * W; i++) {
		int a = tMax[0] < tMax[1] && tMax[0] < tMax[2] ? 0 : tMax[1] < tMax[2] ? 1 : 2;
		float t = tMax[a];
		cell[a] += stp[a];
		tMax[a] += tDelta[a];
		if (t > reach || !inside(cell[0], cell[1], cell[2])) break;
		if (solid(cell[0], cell[1], cell[2])) {
			memcpy(h.cell, cell, sizeof cell);
			h.n[a] = (float) -stp[a];
			h.t = t;
			i++;
			break;
		}
	}
	h.steps = i;
	return h;
}
static V3 direction(unsigned r, unsigned n, unsigned frame) {
	float z = 1.0f - (2.0f * (float) r + 1.0f) / (float) n, s = sqrtf(fmaxf(1.0f - z * z, 0.0f));
	float a = 2.39996323f * (float) r + 1.618034f * (float) frame;
	return (V3) {s * cosf(a), z, s * sinf(a)};
}

// ---- the GPU ----
static id<MTLComputePipelineState> pipeline(id<MTLLibrary> lib, NSString *name) {
	NSError *e = nil;
	id<MTLComputePipelineState> p = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:name] error:&e];
	if (!p) { printf("FAIL %s: %s\n", name.UTF8String, e.localizedDescription.UTF8String); exit(1); }
	return p;
}
static void dispatch(id<MTLComputeCommandEncoder> enc, id<MTLComputePipelineState> pso, const Params *p, unsigned threads) {
	[enc setComputePipelineState:pso];
	[enc setBytes:p length:sizeof *p atIndex:0];
	[enc setBuffer:occBuf offset:0 atIndex:1];
	[enc setBuffer:colBuf offset:0 atIndex:2];
	[enc setBuffer:placeBuf offset:0 atIndex:3];
	[enc setBuffer:rayBuf offset:0 atIndex:4];
	[enc setBuffer:cubeBuf offset:0 atIndex:5];
	NSUInteger w = pso.maxTotalThreadsPerThreadgroup < 256 ? pso.maxTotalThreadsPerThreadgroup : 256;
	[enc dispatchThreads:MTLSizeMake(threads, 1, 1) threadsPerThreadgroup:MTLSizeMake(w, 1, 1)];
}
static unsigned probes(const Params *p) { return p->mode[2] ? p->mode[3] : p->grid[0] * p->grid[1] * p->grid[2]; }
// One pass of one kernel, alone in its command buffer; the GPU's own time for it, in ms.
static double run(id<MTLComputePipelineState> pso, const Params *p, unsigned threads) {
	id<MTLCommandBuffer> cb = [queue commandBuffer];
	id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
	dispatch(enc, pso, p, threads);
	[enc endEncoding];
	[cb commit];
	[cb waitUntilCompleted];
	if (cb.error) { printf("FAIL the GPU: %s\n", cb.error.localizedDescription.UTF8String); exit(1); }
	return (cb.GPUEndTime - cb.GPUStartTime) * 1000.0;
}
// The same pass, committed and not waited for: timed passes go to the GPU back to back, since a GPU that waits between
// command buffers lets its clock fall and gives times up to twice as long. Read the time once the queue has drained.
static id<MTLCommandBuffer> send(id<MTLComputePipelineState> pso, const Params *p, unsigned threads) {
	id<MTLCommandBuffer> cb = [queue commandBuffer];
	id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
	dispatch(enc, pso, p, threads);
	[enc endEncoding];
	[cb commit];
	return cb;
}
static double took(id<MTLCommandBuffer> cb) {
	[cb waitUntilCompleted];
	if (cb.error) { printf("FAIL the GPU: %s\n", cb.error.localizedDescription.UTF8String); exit(1); }
	return (cb.GPUEndTime - cb.GPUStartTime) * 1000.0;
}
static void traceAndGather(const Params *p) {
	run(tracePso, p, probes(p) * p->grid[3]);
	run(gatherPso, p, probes(p));
}
static int cmp(const void *a, const void *b) { double d = *(const double *) a - *(const double *) b; return d < 0 ? -1 : d > 0; }
static float halfToFloat(unsigned short h) {
	int e = (h >> 10) & 31, m = h & 1023;
	float v = e == 0 ? ldexpf((float) m, -24) : ldexpf((float) (m | 1024), e - 25);
	return h & 0x8000 ? -v : v;
}

// ---- checks ----
static void checkWalk(void) {
	hills();
	unsigned n = 64, count = 512, frame = 3, bad = 0, hits = 0;
	float (*pl)[4] = placeBuf.contents;
	for (unsigned i = 0; i < count; i++) {
		int x = 8 + (int) (hash(i, 1, 0) % 112u), z = 8 + (int) (hash(i, 2, 0) % 112u), y = 6 + (int) (hash(i, 3, 0) % 110u);
		pl[i][0] = (float) x + 0.5f; pl[i][1] = (float) y + 0.5f; pl[i][2] = (float) z + 0.5f; pl[i][3] = 0.0f;
	}
	Params p = {{0, 0, 0, 1}, {1, 1, 1, n}, {SUN[0], SUN[1], SUN[2], 48.0f}, {2, frame, 1, count}};
	run(tracePso, &p, count * n);
	const unsigned short *rays = rayBuf.contents;
	V3 sun = {SUN[0], SUN[1], SUN[2]};
	for (unsigned i = 0; i < count; i++) {
		V3 from = {pl[i][0], pl[i][1], pl[i][2]};
		int dead = solid((int) from.x, (int) from.y, (int) from.z);
		for (unsigned r = 0; r < n; r++) {
			const unsigned short *g = rays + 4 * (i * n + r);
			float steps = halfToFloat(g[3]);
			if (dead) { bad += steps >= 0.0f; continue; }
			V3 d = direction(r, n, frame);
			Hit h = walk(from, d, 48.0f);
			int want = h.steps;
			float lit = 0.0f;
			if (h.t >= 0.0f) {
				hits++;
				lit = fmaxf(h.n[0] * sun.x + h.n[1] * sun.y + h.n[2] * sun.z, 0.0f);
				if (lit > 0.0f) {
					V3 at = {from.x + d.x * h.t + h.n[0] * 0.01f, from.y + d.y * h.t + h.n[1] * 0.01f, from.z + d.z * h.t + h.n[2] * 0.01f};
					Hit s = walk(at, sun, (float) W);
					want += s.steps;
					if (s.t >= 0.0f) lit = 0.0f;
				}
			}
			// the light too: the sky's where nothing is hit, else the sun's on the face times the block's colour
			float light[3] = {1.0f, 1.0f, 1.0f};
			if (h.t >= 0.0f) {
				unsigned c = col[((unsigned) h.cell[1] << 14) | ((unsigned) h.cell[2] << 7) | (unsigned) h.cell[0]];
				light[0] = 3.0f * lit * (float) (c >> 11) / 31.0f;
				light[1] = 3.0f * lit * (float) ((c >> 5) & 63u) / 63.0f;
				light[2] = 3.0f * lit * (float) (c & 31u) / 31.0f;
			}
			// a ray that grazes a cell's corner may step one way in float here and the other on the GPU: allow two cells
			if (fabsf(steps - (float) want) > 2.0f) bad++;
			else for (int k = 0; k < 3; k++) if (fabsf(halfToFloat(g[k]) - light[k]) > 0.01f) { bad++; break; }
		}
	}
	char s[200];
	snprintf(s, sizeof s, "the GPU's walk and light against the same in C: %u rays of 512 places in the hills (%u hit a block), %u differ", count * n, hits, bad);
	say(bad * 1000u < count * n, s); // grazing rays
}

// ---- timings ----
typedef struct { const char *what; Params p; unsigned threads; int gather; double ms[64]; double steps, live; } Row;
static void stats(Row *r) {
	const unsigned short *rays = rayBuf.contents;
	double steps = 0; unsigned live = 0;
	for (unsigned i = 0; i < r->threads; i++) {
		float s = halfToFloat(rays[4 * i + 3]);
		if (s >= 0.0f) { steps += s; live++; }
	}
	r->steps = live ? steps / live : 0.0;
	r->live = (double) live;
}
static void timings(const char *scene, int cx, int cy, int cz, int rounds) {
	if (cy - 31 < 0 || cy + 31 >= W) { printf("FAIL %s: the probes' grid leaves the blocks\n", scene); failed++; return; }
	static Row rows[40];
	int n = 0;
	const unsigned grids[3][3] = {{16, 4, 64}, {16, 4, 128}, {32, 2, 32}}; // probes an axis, spacing, rays a probe
	const float reach[3] = {16.0f, 32.0f, 64.0f};
	static char names[40][96];
	for (int g = 0; g < 3; g++) for (int l = 0; l < 3; l++) for (int m = 2; m >= 0; m--) {
		if (m < 2 && l != 1) continue;
		unsigned dim = grids[g][0]; float sp = (float) grids[g][1];
		float half = sp * (float) (dim - 1) * 0.5f;
		Row *r = &rows[n];
		r->p = (Params) {{(float) cx + 0.5f - half, (float) cy + 0.5f - half, (float) cz + 0.5f - half, sp}, {dim, dim, dim, grids[g][2]},
			{SUN[0], SUN[1], SUN[2], reach[l]}, {(unsigned) m, 0, 0, 0}};
		r->threads = dim * dim * dim * grids[g][2];
		r->gather = 0;
		snprintf(names[n], sizeof names[n], "%5u probes %3.0f apart x %3u rays, reach %2.0f, %s", dim * dim * dim, sp, grids[g][2], reach[l],
			m == 2 ? "colour + sun walk" : m == 1 ? "colour" : "walk alone");
		r->what = names[n++];
		if (m == 2 && l == 1) { // the fold of these rays into the probes
			rows[n] = *r; rows[n].gather = 1;
			snprintf(names[n], sizeof names[n], "%5u probes x %3u rays folded into their six sides", dim * dim * dim, grids[g][2]);
			rows[n].what = names[n]; n++;
		}
	}
	for (int i = 0; i < n; i++) { // warm, and count
		run(tracePso, &rows[i].p, rows[i].threads);
		stats(&rows[i]);
		if (rows[i].gather) run(gatherPso, &rows[i].p, probes(&rows[i].p));
	}
	// every round of every row in one full queue; the frame number turns the rays, so no two passes are the same work
	NSMutableArray<id<MTLCommandBuffer>> *sent = [NSMutableArray array];
	for (int k = -1; k < rounds; k++) for (int i = 0; i < n; i++) { // round -1 brings the GPU up to speed and is not read
		rows[i].p.mode[1] = (unsigned) (k + 2);
		if (rows[i].gather) { send(tracePso, &rows[i].p, rows[i].threads); [sent addObject:send(gatherPso, &rows[i].p, probes(&rows[i].p))]; }
		else [sent addObject:send(tracePso, &rows[i].p, rows[i].threads)];
	}
	for (int k = -1; k < rounds; k++) for (int i = 0; i < n; i++) {
		double ms = took(sent[(NSUInteger) ((k + 1) * n + i)]);
		if (k >= 0) rows[i].ms[k] = ms;
	}
	printf("GPU  %s, probes around block %d %d %d (medians of %d, alternated, the queue kept full; ms, rays sent, share of them from probes in the open, cells a ray)\n",
		scene, cx, cy, cz, rounds);
	for (int i = 0; i < n; i++) {
		qsort(rows[i].ms, (size_t) rounds, sizeof(double), cmp);
		if (rows[i].gather) printf("GPU    %-62s %7.3f ms\n", rows[i].what, rows[i].ms[rounds / 2]);
		else printf("GPU    %-62s %7.3f ms  %8u rays  %3.0f %% open  %5.1f cells\n", rows[i].what, rows[i].ms[rounds / 2], rows[i].threads,
			100.0 * rows[i].live / rows[i].threads, rows[i].steps);
	}
}
// What a surface pays to ask whether it sees each of its 8 probes: 8 short walks from points on the ground.
static void visibilityTimings(int rounds) {
	hills();
	unsigned side = 362, count = side * side;
	float (*pl)[4] = placeBuf.contents;
	for (unsigned i = 0; i < count; i++) {
		float x = 8.0f + 112.0f * ((float) (i % side) + 0.5f) / (float) side, z = 8.0f + 112.0f * ((float) (i / side) + 0.5f) / (float) side;
		pl[i][0] = x; pl[i][1] = (float) height((int) x, (int) z) + 0.01f; pl[i][2] = z; pl[i][3] = 0.0f;
	}
	const float reach[2] = {7.0f, 3.5f};
	double ms[2][64];
	Row r[2];
	for (int l = 0; l < 2; l++) {
		r[l].p = (Params) {{0, 0, 0, 1}, {1, 1, 1, 8}, {SUN[0], SUN[1], SUN[2], reach[l]}, {0, 0, 1, count}};
		r[l].threads = count * 8;
		run(tracePso, &r[l].p, r[l].threads);
		stats(&r[l]);
	}
	NSMutableArray<id<MTLCommandBuffer>> *sent = [NSMutableArray array];
	for (int k = -1; k < rounds; k++) for (int l = 0; l < 2; l++) {
		r[l].p.mode[1] = (unsigned) (k + 2);
		[sent addObject:send(tracePso, &r[l].p, r[l].threads)];
	}
	for (int k = -1; k < rounds; k++) for (int l = 0; l < 2; l++) {
		double t = took(sent[(NSUInteger) ((k + 1) * 2 + l)]);
		if (k >= 0) ms[l][k] = t;
	}
	printf("GPU  a surface's walks toward its 8 probes, from %u points on the hills' ground (8 walks each, any direction)\n", count);
	for (int l = 0; l < 2; l++) {
		qsort(ms[l], (size_t) rounds, sizeof(double), cmp);
		printf("GPU    %8u walks of at most %.1f blocks (probes %d apart) %18s %7.3f ms  %5.1f cells\n", r[l].threads, reach[l], l ? 2 : 4, "",
			ms[l][rounds / 2], r[l].steps);
	}
}

// ---- leaks ----
typedef struct { V3 p, n; int axis, side; } Surf; // side: the ambient cube's side that faces along n
static int surfaces(Surf *out) {
	int n = 0;
	static const int d[6][3] = {{1, 0, 0}, {-1, 0, 0}, {0, 1, 0}, {0, -1, 0}, {0, 0, 1}, {0, 0, -1}};
	for (int y = GROUND; y < GROUND + 5; y++) for (int z = RZ + 1; z < RZ + 8; z++) for (int x = RX + 1; x < RX + 8; x++)
		for (int f = 0; f < 6; f++) {
			if (!solid(x + d[f][0], y + d[f][1], z + d[f][2])) continue;
			Surf *s = &out[n++];
			// the face between this open cell and the block: the normal points back into the room
			s->n = (V3) {(float) -d[f][0], (float) -d[f][1], (float) -d[f][2]};
			s->p = (V3) {(float) x + 0.5f + 0.5f * (float) d[f][0], (float) y + 0.5f + 0.5f * (float) d[f][1], (float) z + 0.5f + 0.5f * (float) d[f][2]};
			s->axis = f / 2;
			s->side = f ^ 1;
		}
	return n;
}
static float luma(const float *c) { return 0.2126f * c[0] + 0.7152f * c[1] + 0.0722f * c[2]; }
// What reaches each surface: a probe of 4096 rays on the surface itself, read on the side its face looks at.
static void truth(const Surf *s, int n, float *out) {
	float (*pl)[4] = placeBuf.contents;
	for (int i = 0; i < n; i++) {
		pl[i][0] = s[i].p.x + s[i].n.x * 0.01f; pl[i][1] = s[i].p.y + s[i].n.y * 0.01f; pl[i][2] = s[i].p.z + s[i].n.z * 0.01f; pl[i][3] = 0.0f;
	}
	Params p = {{0, 0, 0, 1}, {1, 1, 1, 4096}, {SUN[0], SUN[1], SUN[2], (float) W}, {2, 0, 1, (unsigned) n}};
	traceAndGather(&p);
	const float (*cube)[4] = cubeBuf.contents;
	for (int i = 0; i < n; i++) out[i] = luma(cube[i * 6 + s[i].side]);
}
#define MODES 4
static const char *MODE[MODES] = {"all 8", "in the open", "+ facing", "+ seen"};
// The room's surfaces read from a grid of probes `sp` apart, at every place the grid can sit against the room.
// sum[m], worst[m]: over surfaces and grid places, the light read (truth 0) or its distance from the truth; none: surfaces
// left with no probe by the last mode.
static void leak(const Surf *s, int n, const float *want, int sp, double *sum, double *worst, double *none, double *total) {
	const float (*cube)[4] = cubeBuf.contents;
	for (int m = 0; m < MODES; m++) { sum[m] = 0; worst[m] = 0; }
	*none = 0; *total = 0;
	for (int oy = 0; oy < sp; oy++) for (int oz = 0; oz < sp; oz++) for (int ox = 0; ox < sp; ox++) {
		unsigned gx = (unsigned) (9 / sp + 4), gy = (unsigned) (6 / sp + 4), gz = gx;
		float o[3] = {(float) (RX - 2 * sp + ox) + 0.5f, (float) (GROUND - 2 * sp + oy) + 0.5f, (float) (RZ - 2 * sp + oz) + 0.5f};
		Params p = {{o[0], o[1], o[2], (float) sp}, {gx, gy, gz, 256}, {SUN[0], SUN[1], SUN[2], (float) W}, {2, 0, 0, 0}};
		traceAndGather(&p);
		for (int i = 0; i < n; i++) {
			// the 8 probes around the middle of the open cell in front of the face
			float q[3] = {s[i].p.x + 0.5f * s[i].n.x, s[i].p.y + 0.5f * s[i].n.y, s[i].p.z + 0.5f * s[i].n.z}, f[3];
			int b[3];
			for (int a = 0; a < 3; a++) {
				float g = (q[a] - o[a]) / (float) sp;
				b[a] = (int) floorf(g);
				f[a] = g - (float) b[a];
			}
			double acc[MODES] = {0}, wsum[MODES] = {0};
			for (int c = 0; c < 8; c++) {
				int g[3] = {b[0] + (c & 1), b[1] + ((c >> 1) & 1), b[2] + (c >> 2)};
				float w = ((c & 1) ? f[0] : 1.0f - f[0]) * ((c & 2) ? f[1] : 1.0f - f[1]) * ((c & 4) ? f[2] : 1.0f - f[2]);
				const float *side = cube[(((unsigned) g[2] * gy + (unsigned) g[1]) * gx + (unsigned) g[0]) * 6 + (unsigned) s[i].side];
				float l = luma(side);
				int live = side[3] > 0.5f;
				V3 at = {o[0] + (float) (g[0] * sp), o[1] + (float) (g[1] * sp), o[2] + (float) (g[2] * sp)};
				V3 from = {s[i].p.x + s[i].n.x * 0.01f, s[i].p.y + s[i].n.y * 0.01f, s[i].p.z + s[i].n.z * 0.01f};
				V3 d = {at.x - from.x, at.y - from.y, at.z - from.z};
				float dist = sqrtf(d.x * d.x + d.y * d.y + d.z * d.z);
				d.x /= dist; d.y /= dist; d.z /= dist;
				// probes behind the face count less (the weight Majercik et al. 2019 give their probes)
				float facing = 0.5f * (d.x * s[i].n.x + d.y * s[i].n.y + d.z * s[i].n.z) + 0.5f;
				facing = facing * facing + 0.2f;
				Hit h = walk(from, d, dist);
				int seen = h.t < 0.0f;
				acc[0] += w * l; wsum[0] += w;
				if (live) {
					acc[1] += w * l; wsum[1] += w;
					acc[2] += w * facing * l; wsum[2] += w * facing;
					if (seen) { acc[3] += w * facing * l; wsum[3] += w * facing; }
				}
			}
			for (int m = 0; m < MODES; m++) {
				double v = wsum[m] > 1e-6 ? acc[m] / wsum[m] : 0.0, e = fabs(v - (double) want[i]);
				sum[m] += e;
				if (e > worst[m]) worst[m] = e;
			}
			if (wsum[3] <= 1e-6) *none += 1;
			*total += 1;
		}
	}
}
static void leaks(void) {
	static Surf s[400];
	static float want[400];
	static const struct { const char *what; int door, roof; } rooms[3] = {{"closed room", 0, 1}, {"room with a door gap", 1, 1}, {"room with no roof", 0, 0}};
	// open ground first: the whole sky
	room(0, 1);
	Surf ground = {{20.5f, (float) GROUND, 20.5f}, {0, 1, 0}, 1, 2};
	float sky;
	truth(&ground, 1, &sky);
	char t[200];
	snprintf(t, sizeof t, "open ground reads the whole sky: %.3f (1 expected)", sky);
	say(fabsf(sky - 1.0f) < 0.01f, t);
	printf("LEAK a room of 7 x 5 x 7 blocks inside, walls one block thick, on open ground; the sun three times the sky.\n");
	printf("LEAK light in %% of the open sky's. Each cell: mean / worst distance from what reaches the surface, over the room's\n");
	printf("LEAK inner faces and every place the probes' grid can sit. Columns: which of its 8 probes a surface blends.\n");
	for (int r = 0; r < 3; r++) {
		room(rooms[r].door, rooms[r].roof);
		int n = surfaces(s);
		truth(s, n, want);
		double mean = 0, top = 0;
		for (int i = 0; i < n; i++) { mean += want[i]; if (want[i] > top) top = want[i]; }
		mean /= n;
		if (r == 0) {
			snprintf(t, sizeof t, "a closed room gets no light: %d faces, most %.4f", n, top);
			say(top == 0.0, t);
		}
		printf("LEAK %s: %d faces, %.1f %% reaches them on average (most %.1f)\n", rooms[r].what, n, 100.0 * mean, 100.0 * top);
		printf("LEAK   %-10s %16s %16s %16s %16s   %s\n", "probes", MODE[0], MODE[1], MODE[2], MODE[3], "faces that see no probe");
		for (int sp = 4; sp >= 1; sp /= 2) {
			double sum[MODES], worst[MODES], none, total;
			leak(s, n, want, sp, sum, worst, &none, &total);
			printf("LEAK   %d apart  ", sp);
			for (int m = 0; m < MODES; m++) printf(" %7.1f / %5.1f ", 100.0 * sum[m] / total, 100.0 * worst[m]);
			printf("  %5.1f %%\n", 100.0 * none / total);
		}
	}
}

int main(int argc, char **argv) {
	@autoreleasepool {
		if (argc < 2) { fprintf(stderr, "usage: probebench probebench.metal [rounds]\n"); return 2; }
		int rounds = argc > 2 ? atoi(argv[2]) : 15;
		if (rounds < 1 || rounds > 63) rounds = 15;
		dev = MTLCreateSystemDefaultDevice();
		if (!dev) { printf("FAIL no Metal device\n"); return 1; }
		queue = [dev newCommandQueue];
		NSError *e = nil;
		NSString *src = [NSString stringWithContentsOfFile:@(argv[1]) encoding:NSUTF8StringEncoding error:&e];
		if (!src) { printf("FAIL reading %s\n", argv[1]); return 1; }
		MTLCompileOptions *o = [MTLCompileOptions new];
		o.languageVersion = MTLLanguageVersion3_0;
		id<MTLLibrary> lib = [dev newLibraryWithSource:src options:o error:&e];
		if (!lib) { printf("FAIL compiling probebench.metal: %s\n", e.localizedDescription.UTF8String); return 1; }
		tracePso = pipeline(lib, @"pb_trace");
		gatherPso = pipeline(lib, @"pb_gather");
		const NSUInteger maxRays = 1u << 20, maxProbes = 1u << 17;
		occBuf = [dev newBufferWithLength:W * W * W / 8 options:MTLResourceStorageModeShared];
		colBuf = [dev newBufferWithLength:W * W * W * 2 options:MTLResourceStorageModeShared];
		placeBuf = [dev newBufferWithLength:maxProbes * 16 options:MTLResourceStorageModeShared];
		rayBuf = [dev newBufferWithLength:maxRays * 8 options:MTLResourceStorageModeShared];
		cubeBuf = [dev newBufferWithLength:maxProbes * 6 * 16 options:MTLResourceStorageModeShared];
		occ = occBuf.contents;
		col = colBuf.contents;
		printf("probebench on %s, %d rounds\n", dev.name.UTF8String, rounds);
		printf("MEM  the blocks' bitmap %zu KB, a colour a block (5:6:5 bits) %zu KB, both for %d^3 blocks\n", (size_t) W * W * W / 8 / 1024,
			(size_t) W * W * W * 2 / 1024, W);
		printf("MEM  a probe's six sides as 16-bit floats: 48 bytes; 4096 probes %d KB, 32768 probes %d KB\n", 4096 * 48 / 1024, 32768 * 48 / 1024);

		checkWalk();
		hills();
		int cy = height(64, 64) + 2;
		timings("hills", 64, cy, 64, rounds);
		timings("caves under the hills", 64, 36, 64, rounds); // the whole grid between the bedrock and the lowest ground
		visibilityTimings(rounds);
		leaks();
		printf(failed ? "probebench: %d FAILED\n" : "probebench: ALL OK\n", failed);
		return failed != 0;
	}
}
