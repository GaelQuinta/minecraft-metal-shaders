// Copyright 2026 mcopt-shade contributors
//
// Licensed under the Apache License, Version 2.0 (the "License"); you may not use this file except in compliance with the
// License. You may obtain a copy of the License at http://www.apache.org/licenses/LICENSE-2.0. Unless required by applicable
// law or agreed to in writing, software distributed under the License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES
// OR CONDITIONS OF ANY KIND, either express or implied. See the License for the specific language governing permissions and
// limitations under the License.
//
// 3D generated grass blades pass (mcopt.metal.shade.ShadeGrass, resources/mcopt/shade/grass.metal).
// Draws up to three instanced LOD buckets directly into the HDR world target + reversed-Z depth buffer right after
// opaque/cutout terrain finishes. Prefers continuing inside the already-open render encoder (zero Apple Silicon TBDR
// tile store/reload); falls back to a load/store pass when needed. Manual retain/release (-fno-objc-arc).
#import "mcmetal.h"

int mc_shade_bind_render(id<MTLRenderCommandEncoder> r);
void mc_dl_bind_render(id<MTLRenderCommandEncoder> r); // mcdynlight.m: held and moving lights
const char *mc_shade_frame_copy(NSUInteger *len); // mcshade.m

// ---- Shadow casting: the main pass keeps what it drew; the next frame's near cascade draws it again, thinned ----
#define FLORA_PARAMS 256
// ShadeSway carries the trample map: too big for setBytes, so each upload takes the next of a ring of buffers
#define SWAY_RING 8
static id<MTLBuffer> swayRingNext(id<MTLBuffer> *ring, int *slot, id<MTLDevice> device, const void *bytes, NSUInteger len) {
	*slot = (*slot + 1) % SWAY_RING;
	if (!ring[*slot] || ring[*slot].length < len) {
		[ring[*slot] release];
		ring[*slot] = [device newBufferWithLength:len options:MTLResourceStorageModeShared];
	}
	memcpy(ring[*slot].contents, bytes, len);
	return ring[*slot];
}
static id<MTLBuffer> grassSwayRing[SWAY_RING], plantSwayRing[SWAY_RING];
static int grassSwaySlot, plantSwaySlot;
#define FLORA_FRAME 1024
typedef struct {
	bool valid;
	id<MTLFunction> vs, fs;
	id<MTLRenderPipelineState> pso;
	MTLPixelFormat psoFormat;
	id<MTLBuffer> instances, verts, texels;
	uint8_t params[FLORA_PARAMS], frame[FLORA_FRAME];
	int paramsLen, frameLen;
	id<MTLBuffer> swayBuf;
	int draws[256 * 4], drawCount;                        // plants
	int start0, count0, start1, count1, blades, verts1;   // blades
} Flora;
static Flora floraGrass, floraPlants;
static float floraShift[4];
static bool floraOn;

// Java, before the shadow passes: how far the camera moved since the last frame (old minus new), and whether to cast
void mc_flora_shift(float x, float y, float z, int on) {
	floraShift[0] = x;
	floraShift[1] = y;
	floraShift[2] = z;
	floraOn = on != 0;
}

static void floraFunctions(Flora *f, id<MTLLibrary> lib, NSString *vs, NSString *fs) {
	[f->vs release];
	[f->fs release];
	[f->pso release];
	f->pso = nil;
	f->valid = false;
	f->vs = [lib newFunctionWithName:vs];
	f->fs = [lib newFunctionWithName:fs];
}

static void floraRecord(Flora *f, const void *params, int paramsLen, id<MTLBuffer> swayBuf, id<MTLBuffer> instances) {
	NSUInteger frameLen = 0;
	const char *frame = mc_shade_frame_copy(&frameLen);
	f->valid = false;
	if (!floraOn || !frame || paramsLen > FLORA_PARAMS) return;
	f->frameLen = (int)(frameLen < FLORA_FRAME ? frameLen : FLORA_FRAME);
	memcpy(f->frame, frame, (size_t)f->frameLen);
	memcpy(f->params, params, (size_t)paramsLen);
	[swayBuf retain];
	[f->swayBuf release];
	f->swayBuf = swayBuf;
	f->paramsLen = paramsLen;
	[instances retain];
	[f->instances release];
	f->instances = instances;
	f->valid = true;
}

static bool floraBegin(Flora *f, id<MTLRenderCommandEncoder> r, const void *cascade, int cascadeBytes, MTLPixelFormat format) {
	if (!f->valid || !f->vs || !f->fs) return false;
	f->valid = false; // one cast per recording: nothing stale stays behind
	if (!f->pso || f->psoFormat != format) {
		MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
		pd.label = @"mcopt shade: flora casters";
		pd.vertexFunction = f->vs;
		pd.fragmentFunction = f->fs;
		pd.depthAttachmentPixelFormat = format;
		NSError *e = nil;
		[f->pso release];
		f->pso = [r.device newRenderPipelineStateWithDescriptor:pd error:&e];
		f->psoFormat = format;
		[pd release];
		if (!f->pso) {
			NSLog(@"[mcopt] shade: flora casters failed: %@", e);
			return false;
		}
	}
	[r setRenderPipelineState:f->pso];
	[r setCullMode:MTLCullModeNone]; // thin ribbons block light from either side, like the game's cross-shaped plants
	[r setVertexBuffer:f->swayBuf offset:0 atIndex:1];
	[r setVertexBuffer:f->instances offset:0 atIndex:2];
	[r setVertexBytes:f->frame length:(NSUInteger)f->frameLen atIndex:16];
	[r setVertexBytes:cascade length:(NSUInteger)cascadeBytes atIndex:4];
	[r setVertexBytes:floraShift length:sizeof floraShift atIndex:5];
	return true;
}

static void grassEncodeTier(id<MTLRenderCommandEncoder> r, const uint8_t *params, int paramsLen, int blades, int verts,
                            int start, int count, float widthBoost, int drawLod, int segments);

// mcshadow.m, at the end of the near cascade's pass
void mc_flora_cast(id<MTLRenderCommandEncoder> r, const void *cascade, int cascadeBytes, MTLPixelFormat format) {
	if (!floraOn) return;
	Flora *p = &floraPlants;
	if (floraBegin(p, r, cascade, cascadeBytes, format)) {
		[r setVertexBytes:p->params length:(NSUInteger)p->paramsLen atIndex:0];
		[r setFragmentBytes:p->params length:(NSUInteger)p->paramsLen atIndex:0];
		[r setVertexBuffer:p->verts offset:0 atIndex:3];
		[r setFragmentBuffer:p->texels offset:0 atIndex:3];
		for (int i = 0; i < p->drawCount; i++) {
			const int *d = p->draws + i * 4;
			if (d[0] < 0 || d[1] <= 0 || d[2] < 0 || d[3] <= 0) continue;
			if ((NSUInteger)d[0] + (NSUInteger)d[1] > [p->verts length] / 56) continue;
			if ((NSUInteger)d[2] + (NSUInteger)d[3] > [p->instances length] / 16) continue;
			[r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:(NSUInteger)d[0] vertexCount:(NSUInteger)d[1]
			    instanceCount:(NSUInteger)d[3] baseInstance:(NSUInteger)d[2]];
		}
	}
}

#define GRASS_RING 4

typedef struct {
	id<MTLRenderPipelineState> pso;
	id<MTLDepthStencilState> depth;
	id<MTLRenderPipelineState> groundPso;      // blade shadows multiplied onto the block tops
	id<MTLDepthStencilState> groundDepth;      // tested, not written
	id<MTLBuffer> instances[GRASS_RING];
	NSUInteger instCap[GRASS_RING];
	int slot;
	int format;
} GrassState;

GrassState *mc_grass_new(Ctx *ctx) {
	@autoreleasepool {
		GrassState *g = calloc(1, sizeof(GrassState));
		MTLDepthStencilDescriptor *dd = [MTLDepthStencilDescriptor new];
		dd.depthCompareFunction = MTLCompareFunctionGreaterEqual; // reversed Z
		dd.depthWriteEnabled = YES;
		g->depth = [ctx->device newDepthStencilStateWithDescriptor:dd];
		dd.depthWriteEnabled = NO;
		g->groundDepth = [ctx->device newDepthStencilStateWithDescriptor:dd];
		[dd release];
		return g;
	}
}

void mc_grass_free(GrassState *g) {
	if (!g) return;
	[g->pso release];
	[g->depth release];
	[g->groundPso release];
	[g->groundDepth release];
	for (int i = 0; i < GRASS_RING; i++) [g->instances[i] release];
	free(g);
}

int mc_grass_init(GrassState *g, Ctx *ctx, const char *source, int format, char *err, int errCap) {
	@autoreleasepool {
		if (!g || !ctx || !source) return -1;
		NSError *e = nil;
		MTLCompileOptions *opts = [MTLCompileOptions new];
		opts.mathMode = mc_math();
		id<MTLLibrary> lib = [ctx->device newLibraryWithSource:[NSString stringWithUTF8String:source] options:opts error:&e];
		[opts release];
		if (!lib) {
			if (err && errCap > 0) snprintf(err, (size_t)errCap, "%s", e ? [[e localizedDescription] UTF8String] : "grass library failed");
			return -1;
		}
		id<MTLFunction> vs = [lib newFunctionWithName:@"grass_vs"];
		id<MTLFunction> fs = [lib newFunctionWithName:@"grass_fs"];
		id<MTLFunction> gvs = [lib newFunctionWithName:@"grass_ground_vs"];
		id<MTLFunction> gfs = [lib newFunctionWithName:@"grass_ground_fs"];
		floraFunctions(&floraGrass, lib, @"grass_cast_vs", @"grass_cast_fs");
		[lib release];
		if (!vs || !fs || !gvs || !gfs) {
			[gvs release];
			[gfs release];
			[vs release];
			[fs release];
			if (err && errCap > 0) snprintf(err, (size_t)errCap, "missing grass_vs or grass_fs");
			return -1;
		}
		MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
		pd.label = @"mcopt shade: 3D grass blades";
		pd.vertexFunction = vs;
		pd.fragmentFunction = fs;
		pd.colorAttachments[0].pixelFormat = (MTLPixelFormat)format;
		pd.colorAttachments[0].blendingEnabled = NO;
		pd.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
		id<MTLRenderPipelineState> pso = [ctx->device newRenderPipelineStateWithDescriptor:pd error:&e];
		pd.label = @"mcopt shade: 3D grass ground shadows";
		pd.vertexFunction = gvs;
		pd.fragmentFunction = gfs;
		pd.colorAttachments[0].blendingEnabled = YES;
		pd.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorDestinationColor;
		pd.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorZero;
		pd.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorZero;
		pd.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOne;
		id<MTLRenderPipelineState> groundPso = [ctx->device newRenderPipelineStateWithDescriptor:pd error:&e];
		[gvs release];
		[gfs release];
		[pd release];
		[vs release];
		[fs release];
		if (!pso || !groundPso) {
			[pso release];
			[groundPso release];
			if (err && errCap > 0) snprintf(err, (size_t)errCap, "%s", e ? [[e localizedDescription] UTF8String] : "grass pipeline failed");
			return -1;
		}
		[g->pso release];
		g->pso = pso;
		[g->groundPso release];
		g->groundPso = groundPso;
		g->format = format;
		return 0;
	}
}

static void grassEncodeTier(id<MTLRenderCommandEncoder> r, const uint8_t *params, int paramsLen, int blades, int verts,
                            int start, int count, float widthBoost, int drawLod, int segments) {
	if (count <= 0 || blades <= 0 || verts <= 0) return;
	uint8_t pbuf[128];
	int copyLen = paramsLen < 128 ? paramsLen : 128;
	memcpy(pbuf, params, (size_t)copyLen);
	float *fp = (float *)pbuf;
	uint32_t *up = (uint32_t *)pbuf;
	// lod (offset 48 bytes = float[12..15])
	fp[12] = (float)blades;
	fp[13] = (float)verts;
	fp[14] = (float)drawLod;
	fp[15] = (float)segments;
	// motion.w (offset 80 bytes = float[23]): widthBoost
	fp[23] = widthBoost;
	// range (offset 96 bytes = uint[24..27])
	up[24] = (uint32_t)start;
	up[25] = (uint32_t)count;
	[r setVertexBytes:pbuf length:112 atIndex:0];
	[r setFragmentBytes:pbuf length:112 atIndex:0];
	[r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:(NSUInteger)(blades * verts) instanceCount:(NSUInteger)count];
}

int mc_grass_draw(GrassState *g, Enc *enc, id<MTLTexture> color, id<MTLTexture> depth, int liveW, int liveH,
                  const void *params, int paramsLen, const void *sway, int swayLen,
                  const void *instances, int instBytes,
                  int lod0Start, int lod0Count, int lod0Blades, int lod0Verts, int lod0Segs,
                  int lod1Start, int lod1Count, int lod1Blades, int lod1Verts,
                  int lod2Start, int lod2Count, int lod2Blades, int lod2Verts) {
	@autoreleasepool {
		if (!g || !g->pso || !enc || !color || !depth || !instances || instBytes <= 0 || !params || paramsLen < 112) return 0;
		if (lod0Count <= 0 && lod1Count <= 0 && lod2Count <= 0) return 0;
		if (liveW <= 0 || liveH <= 0) return 0;

		int s = g->slot;
		g->slot = (s + 1) % GRASS_RING;
		NSUInteger need = (NSUInteger)instBytes;
		if (!g->instances[s] || g->instCap[s] < need) {
			NSUInteger cap = need < 65536 ? 65536 : ((need + 65535) & ~(NSUInteger)65535);
			[g->instances[s] release];
			g->instances[s] = [enc->ctx->device newBufferWithLength:cap options:MTLResourceStorageModeShared];
			g->instances[s].label = @"mcopt shade: grass instances";
			g->instCap[s] = cap;
		}
		memcpy([g->instances[s] contents], instances, need);

		BOOL reuse = enc->render && enc->colorCount == 1 && enc->colors[0] == color && enc->depth == depth;
		id<MTLRenderCommandEncoder> r = nil;
		if (reuse) {
			r = enc->render;
			enc->tlDepthWritten = 1;
		} else {
			if (mc_tl_restart_ok(enc) != 0) return 0;
			id<MTLCommandBuffer> cb = mc_frame_cmd(enc);
			MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
			rp.colorAttachments[0].texture = color;
			rp.colorAttachments[0].loadAction = MTLLoadActionLoad;
			rp.colorAttachments[0].storeAction = MTLStoreActionStore;
			rp.depthAttachment.texture = depth;
			rp.depthAttachment.loadAction = MTLLoadActionLoad;
			rp.depthAttachment.storeAction = MTLStoreActionStore;
			r = [cb renderCommandEncoderWithDescriptor:rp];
			r.label = @"mcopt shade: 3D grass blades";
		}

		mc_dl_bind_render(r);
		if (!mc_shade_bind_render(r)) {
			if (!reuse) {
				[r endEncoding];
				mc_reopen_why = "after 3D grass";
				mc_render_reopen(enc);
			}
			return 0;
		}
		[r setViewport:(MTLViewport){0, 0, (double)liveW, (double)liveH, 0, 1}];
		[r setCullMode:MTLCullModeNone];
		[r setVertexBuffer:swayRingNext(grassSwayRing, &grassSwaySlot, r.device, sway, (NSUInteger)swayLen) offset:0 atIndex:1];
		[r setVertexBuffer:g->instances[s] offset:0 atIndex:2];


		// One soft oval under each blade (nearest tier, 6 vertices a blade); the blades themselves do not cast
		[r setRenderPipelineState:g->groundPso];
		[r setDepthStencilState:g->groundDepth];
		grassEncodeTier(r, (const uint8_t *)params, paramsLen, lod0Blades, 6, lod0Start, lod0Count, 1.0f, 0, lod0Segs);

		[r setRenderPipelineState:g->pso];
		[r setDepthStencilState:g->depth];
		grassEncodeTier(r, (const uint8_t *)params, paramsLen, lod0Blades, lod0Verts, lod0Start, lod0Count, 1.0f, 0, lod0Segs);
		grassEncodeTier(r, (const uint8_t *)params, paramsLen, lod1Blades, lod1Verts, lod1Start, lod1Count, 1.38f, 1, 1);
		grassEncodeTier(r, (const uint8_t *)params, paramsLen, lod2Blades, lod2Verts, lod2Start, lod2Count, 1.85f, 2, 1);

		if (!reuse) {
			[r endEncoding];
			mc_reopen_why = "after 3D grass";
			mc_render_reopen(enc);
		}
		return 1;
	}
}

// ---- 3D short and tall grass (mcopt.metal.shade.ShadePlants, resources/mcopt/shade/plants.metal) ----

typedef struct {
	id<MTLRenderPipelineState> pso;
	id<MTLDepthStencilState> depth;
	id<MTLBuffer> verts, texels; // static until the meshes are rebuilt; in-flight command buffers retain the old ones
	id<MTLBuffer> instances[GRASS_RING];
	int slot;
} PlantState;

PlantState *mc_plants_new(Ctx *ctx) {
	@autoreleasepool {
		PlantState *p = calloc(1, sizeof(PlantState));
		MTLDepthStencilDescriptor *dd = [MTLDepthStencilDescriptor new];
		dd.depthCompareFunction = MTLCompareFunctionGreaterEqual; // reversed Z
		dd.depthWriteEnabled = YES;
		p->depth = [ctx->device newDepthStencilStateWithDescriptor:dd];
		[dd release];
		return p;
	}
}

int mc_plants_init(PlantState *p, Ctx *ctx, const char *source, int format, char *err, int errCap) {
	@autoreleasepool {
		if (!p || !ctx || !source) return -1;
		NSError *e = nil;
		MTLCompileOptions *opts = [MTLCompileOptions new];
		opts.mathMode = mc_math();
		id<MTLLibrary> lib = [ctx->device newLibraryWithSource:[NSString stringWithUTF8String:source] options:opts error:&e];
		[opts release];
		floraFunctions(&floraPlants, lib, @"plants_cast_vs", @"plants_cast_fs");
		id<MTLFunction> vs = [lib newFunctionWithName:@"plants_vs"];
		id<MTLFunction> fs = [lib newFunctionWithName:@"plants_fs"];
		[lib release];
		id<MTLRenderPipelineState> pso = nil;
		if (vs && fs) {
			MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
			pd.label = @"mcopt shade: 3D plants";
			pd.vertexFunction = vs;
			pd.fragmentFunction = fs;
			pd.colorAttachments[0].pixelFormat = (MTLPixelFormat)format;
			pd.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
			pso = [ctx->device newRenderPipelineStateWithDescriptor:pd error:&e];
			[pd release];
		}
		[vs release];
		[fs release];
		if (!pso) {
			if (err && errCap > 0) snprintf(err, (size_t)errCap, "%s", e ? [[e localizedDescription] UTF8String] : "plant pipeline failed");
			return -1;
		}
		[p->pso release];
		p->pso = pso;
		return 0;
	}
}

int mc_plants_assets(PlantState *p, Ctx *ctx, const void *verts, int vertBytes, const void *texels, int texelBytes) {
	@autoreleasepool {
		if (!p || !ctx || vertBytes <= 0 || texelBytes <= 0) return -1;
		[p->verts release];
		[p->texels release];
		p->verts = [ctx->device newBufferWithBytes:verts length:(NSUInteger)vertBytes options:MTLResourceStorageModeShared];
		p->texels = [ctx->device newBufferWithBytes:texels length:(NSUInteger)texelBytes options:MTLResourceStorageModeShared];
		return p->verts && p->texels ? 0 : -1;
	}
}

// draws: drawCount x {vertexStart, vertexCount, instanceStart, instanceCount}
int mc_plants_draw(PlantState *p, Enc *enc, id<MTLTexture> color, id<MTLTexture> depth, int liveW, int liveH,
                   const void *params, int paramsLen, const void *sway, int swayLen, const void *instances, int instBytes,
                   const int *draws, int drawCount) {
	@autoreleasepool {
		if (!p || !p->pso || !p->verts || !enc || !color || !depth || instBytes <= 0 || drawCount <= 0 || liveW <= 0 || liveH <= 0) return 0;
		int s = p->slot;
		p->slot = (s + 1) % GRASS_RING;
		NSUInteger need = (NSUInteger)instBytes;
		if (!p->instances[s] || [p->instances[s] length] < need) {
			[p->instances[s] release];
			p->instances[s] = [enc->ctx->device newBufferWithLength:(need + 65535) & ~(NSUInteger)65535 options:MTLResourceStorageModeShared];
		}
		memcpy([p->instances[s] contents], instances, need);

		BOOL reuse = enc->render && enc->colorCount == 1 && enc->colors[0] == color && enc->depth == depth;
		id<MTLRenderCommandEncoder> r = nil;
		if (reuse) {
			r = enc->render;
			enc->tlDepthWritten = 1;
		} else {
			if (mc_tl_restart_ok(enc) != 0) return 0;
			id<MTLCommandBuffer> cb = mc_frame_cmd(enc);
			MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
			rp.colorAttachments[0].texture = color;
			rp.colorAttachments[0].loadAction = MTLLoadActionLoad;
			rp.colorAttachments[0].storeAction = MTLStoreActionStore;
			rp.depthAttachment.texture = depth;
			rp.depthAttachment.loadAction = MTLLoadActionLoad;
			rp.depthAttachment.storeAction = MTLStoreActionStore;
			r = [cb renderCommandEncoderWithDescriptor:rp];
			r.label = @"mcopt shade: 3D plants";
		}
		id<MTLBuffer> plantSway = swayRingNext(plantSwayRing, &plantSwaySlot, enc->ctx->device, sway, (NSUInteger)swayLen);
		floraRecord(&floraPlants, params, paramsLen, plantSway, p->instances[s]);
		[p->verts retain];
		[floraPlants.verts release];
		floraPlants.verts = p->verts;
		[p->texels retain];
		[floraPlants.texels release];
		floraPlants.texels = p->texels;
		floraPlants.drawCount = drawCount < 256 ? drawCount : 256;
		memcpy(floraPlants.draws, draws, (size_t)floraPlants.drawCount * 4 * sizeof(int));
		int drew = 0;
		if (mc_shade_bind_render(r)) {
			mc_dl_bind_render(r);
			[r setViewport:(MTLViewport){0, 0, (double)liveW, (double)liveH, 0, 1}];
			[r setCullMode:MTLCullModeNone];
			[r setRenderPipelineState:p->pso];
			[r setDepthStencilState:p->depth];
			[r setVertexBytes:params length:(NSUInteger)paramsLen atIndex:0];
			[r setFragmentBytes:params length:(NSUInteger)paramsLen atIndex:0];
			[r setVertexBuffer:plantSway offset:0 atIndex:1];
			[r setFragmentBuffer:plantSway offset:0 atIndex:1];
			[r setVertexBuffer:p->instances[s] offset:0 atIndex:2];
			[r setVertexBuffer:p->verts offset:0 atIndex:3];
			[r setFragmentBuffer:p->texels offset:0 atIndex:3];
			for (int i = 0; i < drawCount; i++) {
				const int *d = draws + i * 4;
				// never hand the GPU a range outside the mesh or instance buffer: a bad count hangs the whole Mac
				if (d[0] < 0 || d[1] <= 0 || d[2] < 0 || d[3] <= 0) continue;
				if ((NSUInteger)d[0] + (NSUInteger)d[1] > [p->verts length] / 56) continue; // 56 bytes per PlantVertex
				if ((NSUInteger)d[2] + (NSUInteger)d[3] > need / 16) continue;              // 16 bytes per PlantInstance
				[r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:(NSUInteger)d[0] vertexCount:(NSUInteger)d[1]
				    instanceCount:(NSUInteger)d[3] baseInstance:(NSUInteger)d[2]];
			}
			drew = 1;
		}
		if (!reuse) {
			[r endEncoding];
			mc_reopen_why = "after 3D plants";
			mc_render_reopen(enc);
		}
		return drew;
	}
}
