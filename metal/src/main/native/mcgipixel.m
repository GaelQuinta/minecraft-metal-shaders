// Copyright 2026 mcopt-shade contributors. Apache-2.0.
#import "mcgi.h"
#if __has_include(<MetalFX/MTLFXTemporalDenoisedScaler.h>)
#import <MetalFX/MetalFX.h>
#define GI_HAS_METALFX_DENOISER 1
#else
#define GI_HAS_METALFX_DENOISER 0
#endif
#include <stdio.h>

typedef struct {
	Ctx *ctx;
	id<MTLComputePipelineState> trace;
	id<MTLFunctionHandle> alphaHandle;
	id<MTLIntersectionFunctionTable> alphaTable;
	id<MTLBuffer> alphaTexels;
	id<MTLFunction> vs, fs;
	NSMutableDictionary *composites;
	id<MTLTexture> material, rasterDepth, replaced;
	// Full-screen composition fetches the loaded scene colour directly from the tile.
	id<MTLTexture> raw, diffuse, normal, specular, roughness, motion, depth, mask, reactive, exposure, output;
	id<MTLTexture> entityHistory[2];
	int historyRead, entityHistoryReady;
	id denoiser; // macOS 26 object, created only after the availability check
	int allocW, allocH, w, h, renderW, renderH, divisor, reset, denoisedLast, hasLighting, lastReset;
	simd_float4 previousSun, previousSky, previousLightDir;
	uint64_t sceneSerial;
	simd_int4 sceneOrigin;
	GiChanges edits;
	int editFrames;
} GiPixel;
extern id<MTLBuffer> mc_shade_gpu_buffer(void);

static id<MTLTexture> giPixelTexture(GiPixel *s, MTLPixelFormat format, int w, int h, MTLTextureUsage usage,
                                     NSString *name) {
	MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format
	                                                                             width:w
	                                                                            height:h
	                                                                         mipmapped:NO];
	d.storageMode = MTLStorageModePrivate;
	d.usage = usage;
	id<MTLTexture> t = [s->ctx->device newTextureWithDescriptor:d];
	t.label = name;
	return t;
}
static void giPixelReleaseImages(GiPixel *s) {
	[s->raw release];
	s->raw = nil;
	[s->diffuse release];
	s->diffuse = nil;
	[s->normal release];
	s->normal = nil;
	[s->specular release];
	s->specular = nil;
	[s->roughness release];
	s->roughness = nil;
	[s->motion release];
	s->motion = nil;
	[s->depth release];
	s->depth = nil;
	[s->mask release];
	s->mask = nil;
	for (int i = 0; i < 2; i++) {
		[s->entityHistory[i] release];
		s->entityHistory[i] = nil;
	}
	s->entityHistoryReady = 0;
	[s->reactive release];
	s->reactive = nil;
	[s->exposure release];
	s->exposure = nil;
	[s->output release];
	s->output = nil;
	[s->denoiser release];
	s->denoiser = nil;
	s->w = s->h = 0;
	s->reset = 1;
	s->hasLighting = 0;
	s->sceneSerial = 0;
	s->editFrames = 0;
}
void mc_gipixel_free(GiPixel *s) {
	if (!s)
		return;
	giPixelReleaseImages(s);
	[s->material release];
	[s->rasterDepth release];
	[s->replaced release];
	[s->alphaHandle release];
	[s->alphaTable release];
	[s->alphaTexels release];
	[s->trace release];
	[s->vs release];
	[s->fs release];
	[s->composites release];
	free(s);
}
GiPixel *mc_gipixel_new(Ctx *ctx, const char *source, char *err, int cap) {
	@autoreleasepool {
		NSError *e = nil;
		MTLCompileOptions *o = [[MTLCompileOptions new] autorelease];
		o.languageVersion = MTLLanguageVersion3_0;
		id<MTLLibrary> lib = [[ctx->device newLibraryWithSource:[NSString stringWithUTF8String:source]
		                                                options:o
		                                                  error:&e] autorelease];
		if (!lib) {
			snprintf(err, cap, "Per-pixel GI shader: %s", e.localizedDescription.UTF8String);
			return NULL;
		}
		GiPixel *s = calloc(1, sizeof(*s));
		if (!s) {
			snprintf(err, cap, "Cannot allocate GI tracer");
			return NULL;
		}
		s->ctx = ctx;
		s->composites = [NSMutableDictionary new];
		s->vs = [lib newFunctionWithName:@"gi_pixel_vs"];
		s->fs = [lib newFunctionWithName:@"gi_pixel_compose"];
		id<MTLFunction> ifn = [[lib newFunctionWithName:@"gi_pixel_trace"] autorelease];
		id<MTLFunction> alpha = [[lib newFunctionWithName:@"gi_cutout"] autorelease];
		if (ifn && alpha) {
			MTLComputePipelineDescriptor *pd = [[MTLComputePipelineDescriptor new] autorelease];
			pd.computeFunction = ifn;
			MTLLinkedFunctions *linked = [[MTLLinkedFunctions new] autorelease];
			linked.functions = @[ alpha ];
			pd.linkedFunctions = linked;
			s->trace = [ctx->device newComputePipelineStateWithDescriptor:pd options:0 reflection:nil error:&e];
			s->alphaHandle = [[s->trace functionHandleWithFunction:alpha] retain];
		}
		if (!s->trace || !s->alphaHandle || !s->vs || !s->fs) {
			snprintf(err, cap, "Chunk GI pipeline: %s", e.localizedDescription.UTF8String);
			mc_gipixel_free(s);
			return NULL;
		}
		s->reset = 1;
		return s;
	}
}
typedef struct {
	MTLTextureUsage raw, diffuse, normal, specular, roughness, motion, depth, mask, reactive, output;
} GiGuideUsage;

static GiGuideUsage giCreateDenoiser(GiPixel *s, int w, int h) {
	GiGuideUsage usage = {0};
#if GI_HAS_METALFX_DENOISER
	if (@available(macOS 26.0, *)) {
		if ([MTLFXTemporalDenoisedScalerDescriptor supportsDevice:s->ctx->device]) {
			MTLFXTemporalDenoisedScalerDescriptor *d = [[MTLFXTemporalDenoisedScalerDescriptor new] autorelease];
			d.inputWidth = w;
			d.inputHeight = h;
			d.outputWidth = w;
			d.outputHeight = h;
			d.colorTextureFormat = MTLPixelFormatRGBA16Float;
			d.depthTextureFormat = MTLPixelFormatR32Float;
			d.motionTextureFormat = MTLPixelFormatRG16Float;
			d.diffuseAlbedoTextureFormat = MTLPixelFormatRGBA16Float;
			d.specularAlbedoTextureFormat = MTLPixelFormatRGBA16Float;
			d.normalTextureFormat = MTLPixelFormatRGBA16Float;
			d.roughnessTextureFormat = MTLPixelFormatR8Unorm;
			d.outputTextureFormat = MTLPixelFormatRGBA16Float;
			d.denoiseStrengthMaskTextureEnabled = YES;
			d.denoiseStrengthMaskTextureFormat = MTLPixelFormatR8Unorm;
			d.reactiveMaskTextureEnabled = YES;
			d.reactiveMaskTextureFormat = MTLPixelFormatR8Unorm;
			d.autoExposureEnabled = NO;
			id<MTLFXTemporalDenoisedScaler> denoiser = [d newTemporalDenoisedScalerWithDevice:s->ctx->device];
			s->denoiser = denoiser;
			usage.raw = denoiser.colorTextureUsage;
			usage.diffuse = denoiser.diffuseAlbedoTextureUsage;
			usage.normal = denoiser.normalTextureUsage;
			usage.specular = denoiser.specularAlbedoTextureUsage;
			usage.roughness = denoiser.roughnessTextureUsage;
			usage.motion = denoiser.motionTextureUsage;
			usage.depth = denoiser.depthTextureUsage;
			usage.mask = denoiser.denoiseStrengthMaskTextureUsage;
			usage.output = denoiser.outputTextureUsage;
#if __MAC_OS_X_VERSION_MAX_ALLOWED >= 270000
			if (@available(macOS 27.0, *))
				usage.reactive = denoiser.reactiveMaskTextureUsage;
			else
#endif
				usage.reactive = denoiser.reactiveTextureUsage;
		}
	}
#endif
	return usage;
}

// Clear only our guides. The world target keeps its normal clear/preserve semantics.
int mc_gipixel_begin(GiPixel *s, Enc *enc, int aw, int ah, int rw, int rh, int divisor, int dynamicResolution) {
	@autoreleasepool {
		if (rw < 1 || rh < 1 || aw < rw || ah < rh)
			return 0;
		divisor = divisor == 4 ? 4 : divisor == 2 ? 2 : 1;
		int w = (rw + divisor - 1) / divisor, h = (rh + divisor - 1) / divisor;
		// MetalFX has a fixed-size history. Keep the guide grid while Auto makes small changes
		// to the upstream viewport. Normalize the active viewport to that grid in the trace pass.
		// Large DRS moves, user-selected resolutions, window resizes and GI scale changes reallocate.
		bool sameAllocation = s->allocW == aw && s->allocH == ah && s->divisor == divisor;
		if (dynamicResolution && sameAllocation && s->w > 0 && s->h > 0 && abs(w - s->w) * 6 <= s->w &&
		    abs(h - s->h) * 6 <= s->h) {
			w = s->w;
			h = s->h;
		}
		s->divisor = divisor;

		s->renderW = rw;
		s->renderH = rh;
		if (s->allocW != aw || s->allocH != ah || !s->material || !s->rasterDepth || !s->replaced) {
			[s->material release];
			[s->rasterDepth release];
			[s->replaced release];
			MTLTextureUsage use = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
			s->material = giPixelTexture(s, MTLPixelFormatRGBA16Float, aw, ah, use, @"GI raster material");
			s->rasterDepth =
			    giPixelTexture(s, MTLPixelFormatR32Float, aw, ah, use, @"GI exact raster depth");
			s->replaced =
			    giPixelTexture(s, MTLPixelFormatRGBA16Float, aw, ah, use, @"GI previous lighting contribution");
			s->allocW = aw;
			s->allocH = ah;
			s->reset = 1;
		}
		if (s->w != w || s->h != h || !s->raw) {
			giPixelReleaseImages(s);
			GiGuideUsage usage = giCreateDenoiser(s, w, h);
			MTLTextureUsage rw = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
			// MetalFX reports its exact required usage. All guides are explicitly initialized by the trace kernel.
			s->raw = giPixelTexture(s, MTLPixelFormatRGBA16Float, w, h, rw | usage.raw, @"GI noisy linear radiance");
			s->diffuse = giPixelTexture(s, MTLPixelFormatRGBA16Float, w, h, rw | usage.diffuse, @"GI diffuse albedo");
			s->normal = giPixelTexture(s, MTLPixelFormatRGBA16Float, w, h, rw | usage.normal, @"GI world normals");
			s->specular =
			    giPixelTexture(s, MTLPixelFormatRGBA16Float, w, h, rw | usage.specular, @"GI zero specular albedo");
			s->roughness =
			    giPixelTexture(s, MTLPixelFormatR8Unorm, w, h, rw | usage.roughness, @"GI diffuse roughness");
			s->motion = giPixelTexture(s, MTLPixelFormatRG16Float, w, h, rw | usage.motion, @"GI camera motion");
			s->depth = giPixelTexture(s, MTLPixelFormatR32Float, w, h, rw | usage.depth, @"GI reversed depth");
			s->mask = giPixelTexture(s, MTLPixelFormatR8Unorm, w, h, rw | usage.mask, @"GI invalid surface mask");
			s->reactive =
			    giPixelTexture(s, MTLPixelFormatR8Unorm, w, h, rw | usage.reactive, @"GI local edit history mask");
			s->exposure = giPixelTexture(s, MTLPixelFormatR16Float, 1, 1, rw, @"GI exposure hint");
			s->output = giPixelTexture(s, MTLPixelFormatRGBA16Float, w, h, rw | usage.output,
			                           @"GI MetalFX denoised radiance");
			for (int i = 0; i < 2; i++)
				s->entityHistory[i] = giPixelTexture(s, MTLPixelFormatR32Uint, w, h, rw, @"GI entity surface history");
			s->w = w;
			s->h = h;
		}
		if (!s->material || !s->rasterDepth || !s->replaced || !s->raw || !s->diffuse || !s->normal || !s->specular ||
		    !s->roughness || !s->motion || !s->depth || !s->mask || !s->reactive || !s->exposure || !s->output || !s->entityHistory[0] || !s->entityHistory[1]) {
			giPixelReleaseImages(s);
			return 0;
		}
		id<MTLCommandBuffer> cb = mc_frame_cmd(enc);
		MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
		id<MTLTexture> ts[] = {s->material, s->rasterDepth, s->replaced};
		for (int i = 0; i < 3; i++) {
			rp.colorAttachments[i].texture = ts[i];
			rp.colorAttachments[i].loadAction = MTLLoadActionClear;
			rp.colorAttachments[i].storeAction = MTLStoreActionStore;
			rp.colorAttachments[i].clearColor = MTLClearColorMake(0, 0, 0, 0);
		}
		id<MTLRenderCommandEncoder> r = [cb renderCommandEncoderWithDescriptor:rp];
		r.label = @"GI clear material guides";
		[r endEncoding];
		return s->denoiser ? 2 : 1;
	}
}
id<MTLTexture> mc_gipixel_target(GiPixel *s, int i) {
	return i == 0 ? s->material : i == 1 ? s->rasterDepth : s->replaced;
}
#if GI_HAS_METALFX_DENOISER
// Compare radiance before exposure: ordinary eye adaptation must not flush GI history.
// Gradual day/weather changes retain history; abrupt intensity/colour/direction changes do not.
static BOOL giPixelRadianceChanged(simd_float4 a, simd_float4 b) {
	float peak = fmaxf(simd_reduce_max(a.xyz), simd_reduce_max(b.xyz));
	return simd_reduce_max(simd_abs(a.xyz - b.xyz)) > fmaxf(.0001f, peak * .15f);
}
static BOOL giPixelLightingChanged(GiPixel *s, const GiPixelParams *p) {
	if (!s->hasLighting)
		return YES;
	if (giPixelRadianceChanged(s->previousSun, p->sun) || giPixelRadianceChanged(s->previousSky, p->sky))
		return YES;
	if (simd_reduce_max(p->sun.xyz) > .001f && simd_reduce_max(s->previousSun.xyz) > .001f) {
		float lengths = simd_length(s->previousLightDir.xyz) * simd_length(p->lightDir.xyz);
		if (lengths > 1e-8f && simd_dot(s->previousLightDir.xyz, p->lightDir.xyz) < lengths * .9961947f)
			return YES; // 5 degrees
	}
	return NO;
}
#endif
// Retain distant temporal samples across edits. Near changed cells, gently favour new samples
// for a few frames while keeping spatial denoising enabled. Coalesce rapid successive edits.
static GiChanges giPixelChanges(GiPixel *s, const GiScene *g, const GiPixelParams *p) {
	simd_int4 origin = {g->params.worldOrigin[0], g->params.worldOrigin[1], g->params.worldOrigin[2],
	                    g->params.info[0]};
	BOOL reset = s->reset || p->control.w || !s->sceneSerial || simd_any(origin != s->sceneOrigin);
	if (reset)
		s->editFrames = 0;
	if (g->serial != s->sceneSerial) {
		if (!reset && g->changes.minimum.w > 0) {
			if (s->editFrames > 0) {
				s->edits.minimum.xyz = simd_min(s->edits.minimum.xyz, g->changes.minimum.xyz);
				s->edits.maximum.xyz = simd_max(s->edits.maximum.xyz, g->changes.maximum.xyz);
			} else
				s->edits = g->changes;
			s->editFrames = 24;
		}
		s->sceneSerial = g->serial;
		s->sceneOrigin = origin;
	}
	GiChanges out = s->edits;
	out.minimum.w = MIN(1.0f, s->editFrames / 8.0f);
	out.maximum.w = s->editFrames == 24 ? 1.0f : 0.0f;
	if (s->editFrames > 0)
		s->editFrames--;
	return out;
}
static BOOL giPixelTrace(GiPixel *s, GiScene *g, Enc *enc, id<MTLCommandBuffer> cb, const GiPixelParams *p,
                         id<MTLTexture> depth, id<MTLBuffer> gpu) {
	GiChanges changes = giPixelChanges(s, g, p);
	// With only point lights (or none), the surface distribution is identical and no
	// diffuse ray can hit an emitter. Keep the cheaper terminal visibility query.
	GiPixelParams traceParams = *p;
	traceParams.movers.z = s->entityHistoryReady && !s->reset && !p->control.w;
	if (!g->areaLightCount && traceParams.settings.w > 1.5)
		traceParams.settings.w = 1;
	id<MTLComputeCommandEncoder> c = mc_profiled_compute(enc, cb, MTLDispatchTypeSerial);
	c.label = @"GI per-pixel hardware paths";
	[c setComputePipelineState:s->trace];
	// Tables are immutable while in flight, just like scene/material snapshots.
	if (s->alphaTexels != g->texels) {
		MTLIntersectionFunctionTableDescriptor *td = [[MTLIntersectionFunctionTableDescriptor new] autorelease];
		td.functionCount = 1;
		id<MTLIntersectionFunctionTable> table = [s->trace newIntersectionFunctionTableWithDescriptor:td];
		if (!table) {
			[c endEncoding];
			[c release];
			return NO;
		}
		[table setFunction:s->alphaHandle atIndex:0];
		[table setBuffer:g->texels offset:0 atIndex:0];
		[s->alphaTable release];
		s->alphaTable = table;
		[s->alphaTexels release];
		s->alphaTexels = [g->texels retain];
	}
	[c setIntersectionFunctionTable:s->alphaTable atBufferIndex:9];
	[c setBuffer:g->details offset:0 atIndex:10];
	[c setBuffer:g->texels offset:0 atIndex:11];
	[c useResource:g->texels usage:MTLResourceUsageRead];
	[c setBuffer:g->instances offset:0 atIndex:8];
	for (id<MTLAccelerationStructure> leaf in g->leaves)
		[c useResource:leaf usage:MTLResourceUsageRead];
	[c setAccelerationStructure:g->scene atBufferIndex:0];
	[c setBuffer:g->faces offset:0 atIndex:1];
	[c setBuffer:g->cells offset:0 atIndex:2];
	[c setBytes:&traceParams length:sizeof(traceParams) atIndex:3];
	[c setBuffer:g->lights offset:0 atIndex:4];
	[c setBuffer:gpu offset:0 atIndex:5];
	uint32_t tileShift = giLightTileShift(g->params.info[0]);
	simd_uint4 lightCounts = {g->lightCount, (p->settings.w > 1.5 || !g->areaLightCount) ? g->binCount : 0,
	                          g->params.info[0] >> tileShift, tileShift};
	[c setBytes:&lightCounts length:sizeof(lightCounts) atIndex:6];
	[c setBuffer:g->lightBins ?: g->lights offset:0 atIndex:12];
	[c setBuffer:g->lightReferences ?: g->lights offset:0 atIndex:13];
	[c setBytes:&changes length:sizeof(changes) atIndex:7];
	[c setBytes:&g->absorbers length:sizeof(g->absorbers) atIndex:14];
	id<MTLTexture> tex[] = {s->material,  s->rasterDepth, depth,    s->raw,  s->diffuse,  s->normal,  s->specular,
	                        s->roughness, s->motion,      s->depth, s->mask, s->exposure, s->reactive, s->entityHistory[s->historyRead], s->entityHistory[s->historyRead ^ 1]};
	[c setTextures:tex withRange:NSMakeRange(0, 15)];
	[c dispatchThreads:MTLSizeMake(s->w, s->h, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
	[c endEncoding];
	[c release];
	s->historyRead ^= 1;
	s->entityHistoryReady = p->movers.w != 0;
	return YES;
}
static id<MTLTexture> giPixelDenoise(GiPixel *s, id<MTLCommandBuffer> cb, const GiPixelParams *p) {
	id<MTLTexture> result = s->raw;
#if GI_HAS_METALFX_DENOISER
	BOOL denoise = p->settings.z > .5 && p->settings.y != 3;
	if (@available(macOS 26.0, *)) {
		if (s->denoiser && denoise) {
			id<MTLFXTemporalDenoisedScaler> d = s->denoiser;
			d.colorTexture = s->raw;
			d.depthTexture = s->depth;
			d.motionTexture = s->motion;
			d.diffuseAlbedoTexture = s->diffuse;
			d.specularAlbedoTexture = s->specular;
			d.normalTexture = s->normal;
			d.roughnessTexture = s->roughness;
			d.denoiseStrengthMaskTexture = s->mask;
			d.reactiveMaskTexture = s->reactive;
			d.outputTexture = s->output;
			d.exposureTexture = s->exposure;
			d.preExposure = 1;
			d.depthReversed = YES;
			d.motionVectorScaleX = 1;
			d.motionVectorScaleY = 1;
			// Denoise the current raster grid 1:1. Its full jitter is included in motion. The existing TAA
			// remains responsible for antialiasing/upscaling the composed scene, so no second unjitter occurs.
			d.jitterOffsetX = 0;
			d.jitterOffsetY = 0;
			s->lastReset = s->reset || p->control.w != 0 || !s->denoisedLast || giPixelLightingChanged(s, p);
			d.shouldResetHistory = s->lastReset;
			d.worldToViewMatrix = p->view;
			simd_float4x4 projection = p->projection;
			// mcopt stores framebuffer rows in GL order, flipped only at presentation.
			for (int i = 0; i < 4; i++)
				projection.columns[i].y = -projection.columns[i].y;
			d.viewToClipMatrix = projection;
			[d encodeToCommandBuffer:cb];
			result = s->output;
		}
	}
#endif
	s->denoisedLast = result == s->output;
	s->reset = 0;
	s->previousSun = p->sun;
	s->previousSky = p->sky;
	s->previousLightDir = p->lightDir;
	s->hasLighting = 1;
	return result;
}
static void giPixelCompose(GiPixel *s, id<MTLCommandBuffer> cb, const GiPixelParams *p, id<MTLTexture> scene,
                           id<MTLTexture> depth, id<MTLBuffer> gpu, id<MTLRenderPipelineState> compose,
                           id<MTLTexture> result, id<MTLBuffer> cells) {
	MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
	rp.colorAttachments[0].texture = scene;
	rp.colorAttachments[0].loadAction = MTLLoadActionLoad;
	rp.colorAttachments[0].storeAction = MTLStoreActionStore;
	id<MTLRenderCommandEncoder> r = [cb renderCommandEncoderWithDescriptor:rp];
	r.label = @"GI composite or diagnostic";
	[r setViewport:(MTLViewport){0, 0, s->renderW, s->renderH, 0, 1}];
	[r setRenderPipelineState:compose];
	[r setFragmentBytes:p length:sizeof(*p) atIndex:0];
	[r setFragmentBuffer:gpu offset:0 atIndex:1];
	[r setFragmentBuffer:cells offset:0 atIndex:2];
	id<MTLTexture> ins[] = {result, s->raw,    s->material, s->replaced, s->rasterDepth,
	                        depth,  s->normal, s->depth,    s->diffuse};
	[r setFragmentTextures:ins withRange:NSMakeRange(1, 9)];
	[r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
	[r endEncoding];
}
int mc_gipixel_resolve(GiPixel *s, GiState *gi, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth,
                       const GiPixelParams *p) {
	if (!s || !gi || !gi->current.scene || !depth || !scene)
		return 0;
	@autoreleasepool {
		GiPixelParams packed = *p;
		packed.screen.z = s->w;
		packed.screen.w = s->h;
		p = &packed;
		NSNumber *key = @(scene.pixelFormat);
		id<MTLRenderPipelineState> compose = s->composites[key];
		if (!compose) {
			NSError *e = nil;
			MTLRenderPipelineDescriptor *pd = [[MTLRenderPipelineDescriptor new] autorelease];
			pd.vertexFunction = s->vs;
			pd.fragmentFunction = s->fs;
			pd.colorAttachments[0].pixelFormat = scene.pixelFormat;
			compose = [s->ctx->device newRenderPipelineStateWithDescriptor:pd error:&e];
			if (!compose) {
				fprintf(stderr, "[mcopt] GI compose: %s\n", e.localizedDescription.UTF8String);
				return 0;
			}
			s->composites[key] = compose;
			[compose release];
		}
		id<MTLCommandBuffer> cb = mc_frame_cmd(enc);
		GiScene *g = &gi->current;
		id<MTLBuffer> gpu = mc_shade_gpu_buffer();
		if (!gpu)
			return 0;
		if (!giPixelTrace(s, g, enc, cb, p, depth, gpu))
			return 0;
		id<MTLTexture> result = giPixelDenoise(s, cb, p);
		giPixelCompose(s, cb, p, scene, depth, gpu, compose, result, g->cells);
		return s->denoisedLast ? 2 : 1;
	}
}

// Classic transparency shares its logical pass with solid draws. Restore the live attachments
// and renderer state so water refraction, glass and particles consume the lit opaque scene.
int mc_gipixel_resolve_opaque(GiPixel *s, GiState *gi, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth,
                              const GiPixelParams *p) {
	if (!s || !enc || !enc->render || enc->colorCount != 4 || enc->colors[0] != scene || enc->depth != depth ||
	    enc->colors[1] != s->material || enc->colors[2] != s->rasterDepth || enc->colors[3] != s->replaced)
		return -1;
	@try {
		return mc_gipixel_resolve(s, gi, enc, scene, depth, p);
	} @finally {
		if (!enc->render) {
			mc_reopen_why = "after diffuse GI";
			mc_render_reopen(enc);
		}
	}
}
