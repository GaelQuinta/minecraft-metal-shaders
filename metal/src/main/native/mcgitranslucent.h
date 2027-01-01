// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// mcopt.shade.ptgi.test.translucents (GI_TEST_TRANSLUCENTS): traced light for stained glass, ice, slime, honey, the water's
// surface and particles, which are drawn after composition and so have no receiver; mcopt.shade.ptgi.test.paneLight
// (mc_gipixel_pane_light) runs it for glass panes' faces alone. Included by mcgipixel.m after the ray
// pipelines; GI-only.
//
// gi_translucent_volume (ptgi_translucent.metal) keeps a light volume of GI_TRANSLUCENT_BLOCKS around the camera inside
// the near grid (it moves when the camera comes within GI_TRANSLUCENT_SLACK blocks of being off centre, carrying its
// texels over by the move; anchored to the world, so a recentre of the near grid alone moves nothing): an ambient cube per block of the light composition gives an opaque receiver in place of the raster's ambient, fill
// and block light. The translucent terrain variant (function constant 66, fragment texture 38: mcown.m, mcwater.m) and the
// particles' GI variant (shade_entity.metal) read it through giTranslucentLight (ptgi_guides.metal). The volume is the
// frame's once the resolve that filled it has run; until its pipeline is built, and with the switch off, there is none and
// those draws are the raster's. Off, nothing is compiled, allocated, encoded or bound.
enum { GI_TRANSLUCENT_BLOCKS = 32, GI_TRANSLUCENT_CAP = 32, GI_TRANSLUCENT_SLACK = 4 };
typedef struct {
	simd_int4 origin; // the volume's corner in grid-local blocks, w 1: estimate every face anew, 2: add one to every face
	simd_uint4 size;  // x texels per axis, y the frame's number, z the running mean's cap, w changed lamps (5: more)
	simd_float4 edits[4]; // the changed lamps (grid-local cell, w the change's luminance); with more, 0 and 1 their box
	simd_int4 shift;      // xyz the volume's move since the last frame (texels), w bit 0: carry the texels over by it, bit 1:
	                      // each face estimated where a surface facing that way lies (the young prior alone, mcgiyoung.h),
	                      // bit 2: glass alone reads it (paneLight without the preview: the corner texel's w is 2), bit 3:
	                      // and no young prior, so only texels within a cell of glass are estimated, bit 4: and those within
	                      // bits 8-15 half blocks of the camera (the first-person hand's, mc_gipixel_hand_reach)
} GiTranslucentVolume;
_Static_assert(sizeof(GiTranslucentVolume) == 112, "GI translucent volume ABI");

static void giTranslucentRelease(GiPixel *s) {
	if (s->translucentLight && currentTranslucentVolume == s->translucentLight) currentTranslucentVolume = nil;
	[s->translucentLight release];
	[s->translucentCount release];
	[s->translucentSpare[0] release];
	[s->translucentSpare[1] release];
	s->translucentLight = s->translucentCount = s->translucentSpare[0] = s->translucentSpare[1] = nil;
}
static id<MTLTexture> giTranslucentTexture(GiPixel *s, MTLPixelFormat format, int n, NSString *label) {
	MTLTextureDescriptor *d = [MTLTextureDescriptor new];
	d.textureType = MTLTextureType3D;
	d.pixelFormat = format;
	d.width = d.height = (NSUInteger)n;
	// (slice 6n's first texel holds the volume's corner in grid-local blocks; the n slices after it mark the glass blocks)
	d.depth = 7 * (NSUInteger)n + 1;
	d.storageMode = MTLStorageModePrivate;
	d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
	id<MTLTexture> t = [s->device newTextureWithDescriptor:d];
	[d release];
	t.label = label;
	return t;
}

static id<MTLBuffer> giGlassKindsBuffer(GiPixel *s);
// The volume after the diffuse trace, in its own encoder and timing stage. Returns this frame's volume, or nil.
static id<MTLTexture> giPixelTranslucent(GiPixel *s, Enc *enc, id<MTLCommandBuffer> cb, const GiPixelParams *p, GiScene *g,
                                         GiEmitterEdit emitter, const GiLightEdits *lamps) {
	// (also for mcopt.shade.ptgi.test.youngPrior, mcgiyoung.h, which only the compute filter reads)
	bool computeFilter = p->settings.z > .5f && p->settings.y != 3 && !(s->denoiser && p->settings.z < 1.5f);
	if (!s->translucents && !s->paneLight && !(s->youngPrior > 0 && !s->priorImage && computeFilter)) {
		giTranslucentRelease(s);
		return nil;
	}
	// Built off the render thread (with light through leaves when that switch is on): no volume until it is ready.
	GiRayPipeline *ray = giRayDeferred(s, GI_TRANSLUCENT_KERNEL, s->leafLight ? GI_RAY_LEAF_LIGHT : 0, NULL);
	if (!ray && s->leafLight) ray = giRayDeferred(s, GI_TRANSLUCENT_KERNEL, 0, NULL);
	if (!ray) return nil;
	int side = (int)p->grid.w, n = MIN(side, GI_TRANSLUCENT_BLOCKS);
	bool fresh = false;
	if (!s->translucentLight || (int)s->translucentLight.width != n) {
		giTranslucentRelease(s);
		s->translucentLight = giTranslucentTexture(s, MTLPixelFormatRGBA16Float, n, @"GI light for translucent surfaces");
		s->translucentCount = giTranslucentTexture(s, MTLPixelFormatR16Float, n, @"GI light for translucent surfaces, estimates");
		s->translucentSpare[0] = giTranslucentTexture(s, MTLPixelFormatRGBA16Float, n, @"GI light for translucent surfaces (moved)");
		s->translucentSpare[1] = giTranslucentTexture(s, MTLPixelFormatR16Float, n, @"GI light for translucent surfaces, estimates (moved)");
		if (!s->translucentLight || !s->translucentCount || !s->translucentSpare[0] || !s->translucentSpare[1]) {
			giTranslucentRelease(s);
			return nil;
		}
		fresh = true;
	}
	// Where the volume lies: around the camera, inside the grid. It stays put (in the world) until the camera comes within
	// GI_TRANSLUCENT_SLACK blocks of being off its centre on an axis, or the grid no longer holds it; then it moves.
	simd_int3 grid = {g->params.worldOrigin[0], g->params.worldOrigin[1], g->params.worldOrigin[2]};
	simd_int3 local = s->translucentWorld.xyz - grid, held = local;
	bool placed = !fresh && s->translucentWorld.w == side;
	for (int k = 0; k < 3; k++) {
		int camera = (int)floorf(-p->grid[k]), wanted = MIN(MAX(camera - n / 2, 0), side - n);
		if (!placed || abs(camera - (local[k] + n / 2)) > GI_TRANSLUCENT_SLACK) local[k] = wanted;
		local[k] = MIN(MAX(local[k], 0), side - n);
	}
	simd_int3 move = local - held;
	bool moved = placed && simd_any(move != 0);
	// A reset, a new volume, a move beyond its own width or a change of light through leaves: every face anew this frame.
	// With the young prior on, a lighting reset keeps the volume: its light is the world's, which the camera jump, hitch or
	// change of options behind a reset leaves as it was.
	bool leaves = (ray->flags & GI_RAY_LEAF_LIGHT) != 0, surfaces = s->youngPrior > 0 && !s->translucents && !s->paneLight;
	// Glass alone reads it, without the young prior: only the texels near glass and the camera are kept (bit 3), so the
	// volume starts anew when that ends.
	// (mcopt.shade.handInScene: the hand reads it around the camera too: with a reach, the texels near glass and those within
	// the reach of the camera (bit 4); without one, every texel)
	bool handNear = s->handLight && s->handReach > 0;
	bool nearGlass = s->paneLight && !s->translucents && !(s->youngPrior > 0) && (!s->handLight || handNear);
	bool anew = fresh || !placed || surfaces != s->translucentSurfaces || (s->translucentNear && !nearGlass) || (p->control.w != 0 && !(s->youngPrior > 0)) || leaves != s->translucentLeaves ||
	            (leaves && s->leafTransmit != s->translucentLeafShare) ||
	            (moved && (abs(move.x) >= n || abs(move.y) >= n || abs(move.z) >= n));
	s->translucentWorld = (simd_int4){grid.x + local.x, grid.y + local.y, grid.z + local.z, side};
	s->translucentLeaves = leaves;
	s->translucentSurfaces = surfaces;
	s->translucentNear = nearGlass;
	s->translucentLeafShare = s->leafTransmit;
	bool carry = moved && !anew;
	// The young prior's warm-up: for priorWarmFrames frames after a new volume, an estimate more on all six faces each frame.
	int warm = 0;
	if (s->youngPrior > 0) {
		if (anew) s->priorWarm = s->priorWarmFrames;
		else if (s->priorWarm > 0) warm = s->priorWarm--;
	} else s->priorWarm = 0;
	GiTranslucentVolume v = {{local.x, local.y, local.z, anew ? 1 : warm ? 2 : 0}, {(uint32_t)n, s->translucentFrame++, GI_TRANSLUCENT_CAP, 0}};
	// (the young prior alone: each face's light at the side of its cell where a surface facing that way lies; with the
	// translucent preview on, the cell's centre, as its draws read it)
	v.shift = (simd_int4){move.x, move.y, move.z, (carry ? 1 : 0) | (surfaces ? 2 : 0) | (s->paneLight && !s->translucents ? 4 : 0) |
	                      (nearGlass ? 8 : 0) | (nearGlass && handNear ? 16 | (int)fminf(ceilf(s->handReach * 2), 255) << 8 : 0)};
	// A moved volume is written into the spare pair from the current one, and the two pairs trade places.
	id<MTLTexture> fromLight = s->translucentLight, fromCount = s->translucentCount;
	if (carry) {
		id<MTLTexture> l = s->translucentSpare[0], c = s->translucentSpare[1];
		s->translucentSpare[0] = s->translucentLight;
		s->translucentSpare[1] = s->translucentCount;
		s->translucentLight = l;
		s->translucentCount = c;
	}
	// The frame that publishes changed lamps (the scene's changed emitters, as the trace and the filter get them): the texels
	// they can reach start anew. Only once per publication.
	if (!anew && g->serial != s->translucentSerial && emitter.minimum.w > 0) {
		int count = lamps && lamps->count >= 1 && lamps->count <= 4 ? lamps->count : 0;
		for (int i = 0; i < count; i++) v.edits[i] = lamps->at[i];
		v.size.w = (uint32_t)count;
		if (!count) {
			v.edits[0] = emitter.minimum;
			v.edits[1] = emitter.maximum;
			v.size.w = 5;
		}
	}
	s->translucentSerial = g->serial;
	MTLComputePassDescriptor *timed = mc_gi_timing_on ? mc_gi_time_compute(cb, GI_TIME_TRANSLUCENT, MTLDispatchTypeSerial) : nil;
	id<MTLComputeCommandEncoder> c = timed ? [[cb computeCommandEncoderWithDescriptor:timed] retain] : mc_profiled_compute(enc, cb, MTLDispatchTypeSerial);
	c.label = @"GI light for translucent surfaces";
	if (!giRayBind(c, cb, ray, g->texels, nil)) {
		[c endEncoding];
		[c release];
		return nil;
	}
	[c setAccelerationStructure:g->scene atBufferIndex:0];
	for (id<MTLAccelerationStructure> leaf in g->leaves)
		[c useResource:leaf usage:MTLResourceUsageRead];
	[c useResource:g->texels usage:MTLResourceUsageRead];
	[c setBuffer:g->faces offset:0 atIndex:1];
	[c setBuffer:g->cells offset:0 atIndex:2];
	[c setBytes:p length:sizeof(*p) atIndex:3];
	[c setBuffer:g->lights offset:0 atIndex:4];
	uint32_t tileShift = giLightTileShift(g->params.info[0]);
	simd_uint4 lightCounts = {g->lightCount, (p->settings.w > 1.5 || !g->areaLightCount) ? g->binCount : 0,
	                          g->params.info[0] >> tileShift, tileShift | (g->directionalBins ? 256u : 0u)};
	[c setBytes:&lightCounts length:sizeof(lightCounts) atIndex:6];
	[c setBuffer:g->instances offset:0 atIndex:8];
	[c setBuffer:g->details offset:0 atIndex:10];
	[c setBuffer:g->texels offset:0 atIndex:11];
	[c setBuffer:g->lightBins ?: g->lights offset:0 atIndex:12];
	[c setBuffer:g->lightReferences ?: g->lights offset:0 atIndex:13];
	[c setBytes:&g->absorbers length:sizeof(g->absorbers) atIndex:14];
	[c setBytes:g->params.worldOrigin length:16 atIndex:15];
	[c setBytes:&v length:sizeof(v) atIndex:16];
	[c setBuffer:giGlassKindsBuffer(s) offset:0 atIndex:18]; // (the glass kinds by block state: which cells are glass blocks)
	if (leaves) [c setBytes:&s->leafTransmit length:sizeof(float) atIndex:17];
	[c setTexture:s->translucentLight atIndex:0];
	[c setTexture:s->translucentCount atIndex:1];
	[c setTexture:carry ? fromLight : s->translucentSpare[0] atIndex:2];
	[c setTexture:carry ? fromCount : s->translucentSpare[1] atIndex:3];
	[c setTexture:s->environment ?: s->material atIndex:22];
	[c dispatchThreads:MTLSizeMake((NSUInteger)n, (NSUInteger)n, (NSUInteger)n) threadsPerThreadgroup:MTLSizeMake(4, 4, 4)];
	[c endEncoding];
	[c release];
	return s->translucentLight;
}

// mcopt.shade.ptgi.test.paneLight, every frame from Java: the volume runs for glass panes too, whose faces read it
// (giTranslucentFaceLight in ptgi_guides.metal) in place of the raster's sky, fill and block light, which vanilla's flood
// fill gives both of a pane's sides alike. Without the translucents preview nothing else reads it: the corner texel says
// so to the translucent terrain, and the particles are not told the frame has it (mc_gipixel_translucent_ready).
// 2 (mcopt.shade.handInScene): as 1, and the first-person hand reads it (mc_gipixel_hand_volume, shade_entity.metal
// MCOPT_HAND_GI): the texels within the hand's reach of the camera are estimated too (mc_gipixel_hand_reach), or every texel.
void mc_gipixel_pane_light(GiPixel *s, int on) {
	if (s) {
		s->paneLight = on != 0;
		s->handLight = on == 2;
	}
}
// mcopt.shade.handInScene.reach, every frame from Java with mode 2: the texels the hand can read, those whose centre lies within
// this many blocks of the camera on every axis (gi_translucent_volume bit 4, in half blocks), are estimated as near glass
// (the others as in mode 1); 0 estimates every texel.
void mc_gipixel_hand_reach(GiPixel *s, float blocks) {
	if (s) s->handReach = isfinite(blocks) ? fminf(fmaxf(blocks, 0), 127) : 0;
}
// Java, after the resolve: 1 when this frame has the volume for the hand (mc_gipixel_pane_light 2).
int mc_gipixel_hand_volume(GiPixel *s) {
	return s && s->handLight && currentTranslucentVolume && currentTranslucentVolume == s->translucentLight ? 1 : 0;
}
// mcopt.shade.ptgi.test.leafLight: the leaves' transmitted share at most, every frame from Java: the author's back light on
// leaves, .5 times his Leaf light setting (shadeLit2's foliage term; 0 to 1.5). Read by the kernels with function constant 67.
void mc_gipixel_leaf_transmit(GiPixel *s, float share) {
	if (s) s->leafTransmit = fminf(fmaxf(share, 0), 1.5f);
}
// The volume of this world frame, for the translucent terrain (mcown.m picks function constant 66, mcwater.m binds it at
// fragment texture 38) and the particles; nil while there is none.
id<MTLTexture> mc_gipixel_translucent_volume(void) { return currentTranslucentVolume; }
// Java, after the resolve: 1 when this frame has the volume (the particles' GI variant then reads it).
int mc_gipixel_translucent_ready(GiPixel *s) {
	return s && s->translucents && currentTranslucentVolume && currentTranslucentVolume == s->translucentLight ? 1 : 0;
}
