// Copyright 2026 mcopt-shade contributors
//
// Licensed under the Apache License, Version 2.0 (the "License"); you may not use this file except in compliance with the
// License. You may obtain a copy of the License at http://www.apache.org/licenses/LICENSE-2.0. Unless required by applicable
// law or agreed to in writing, software distributed under the License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES
// OR CONDITIONS OF ANY KIND, either express or implied. See the License for the specific language governing permissions and
// limitations under the License.
//
// Native shading (-Dmcopt.shade=true): the global resources every render encoder gets bound, for the vertex and fragment
// stages alike (see mcopt.metal.shade.ShadeBindings and resources/mcopt/shade/shade_common.metal):
//   buffer(16)  ShadeFrame, this frame's slot of a ring of shared buffers (written by the CPU at LevelRenderer.render HEAD)
//   texture(16) the sun shadow map: depth2d_array<float>, one slice per cascade, reversed Z (1 = nearest the light)
//   sampler(12) a comparison sampler for it: linear (2x2 hardware PCF), clamp to edge, GreaterEqual
//   texture(17) the sky-view LUT (RGBA16Float), rendered here once per frame (mc_shade_lut_render, sky_lut.metal)
//   sampler(13) linear, clamp to edge, for the LUT
// M2 adds (mc_shade_set_m2):
//   buffer(17)  ShadeLook, the art layer (CPU, same ring slot as ShadeFrame, + 1024 bytes)
//   buffer(18)  ShadeGpu, GPU-written state (auto-exposure); one shared buffer, read by the next frame
//   buffer(19)  ShadeResources, an argument buffer of texture resource IDs (mc_shade_resource), made resident on every encoder
//   buffer(20)  ShadeMeteorBuf, the night's meteors in flight (CPU, the same ring slot; fragment stage only: the sky's)
// and the generic pieces the post chain (mcopt.metal.shade.ShadePost) is built from: libraries, pipelines, textures, and
// full-screen fragment passes / compute dispatches on the frame's command buffer with the globals bound.
// Until a shadow pass provides a map, texture(16) is a 1x1x2 Depth32Float array that is never sampled (ShadeFrame says
// shadows are off), so shaders that declare the slot always have a valid binding of the right type.
// Slots 16-19 (buffers, textures) and samplers 12-15 are reserved for shade; nothing in the backend uses them, except
// mcopt 0.3's own terrain (mcown.m): its draws bind vertex buffers 16-23, vertex texture 17 and samplers 14-15 of their own
// (its fragment stage's slots sit above ours under shading, see terrain.metal OWN_FS_*), and the pass's globals are bound
// again after them (MetalRenderPass.reapplyPipeline, and mc_shade_reopen_hook inside its split passes).
// Manual retain/release (the dylib builds with -fno-objc-arc), like the other files.
#import "mcmetal.h"

typedef struct {
	id<MTLTexture> dummyShadow;
	id<MTLSamplerState> compare;
	id<MTLTexture> lut;
	id<MTLSamplerState> linear;
	id<MTLRenderPipelineState> lutPipeline;
} ShadeState;

// The one state mc_shade_bind binds from (set by mc_shade_new).
static ShadeState *state;

// What mc_shade_bind binds; set from the render thread by mc_shade_set. Not retained here: the Java side owns them and
// keeps them alive while they're set.
static id<MTLBuffer> frameBuffer;
static uint64_t frameOffset;
static id<MTLTexture> shadowMap;
static id<MTLSamplerState> shadowSampler;
// M2 (mc_shade_set_m2): the ShadeLook slot, ShadeGpu, the ShadeResources argument buffer and the textures it names.
static id<MTLBuffer> lookBuffer;
static uint64_t lookOffset;
static id<MTLBuffer> gpuBuffer;
// (shooting stars, meteor showers: mc_shade_set_meteors) ShadeMeteorBuf, in the frame's ring slot. Not retained either.
static id<MTLBuffer> meteorBuffer;
static uint64_t meteorOffset;
// (real moon map) albedo and normal atlases, retained here; fragment textures 40 and 41 (sky.fs.metal), the dummy while nil.
static id<MTLTexture> moonMaps[2];

// ShadeGpu for passes encoded elsewhere (mctaa.m's resolve reads the exposure ratio from it); nil before mc_shade_set_m2.
id<MTLBuffer> mc_shade_gpu_buffer(void) { return gpuBuffer; }
#define SHADE_RESOURCES 24  // entries of ShadeResources (shade_look.metal) through endNoise3d (22 endVoid, 23 storm noise 3D)
// ShadeResources is a ring like ShadeFrame (mc_shade_resources_advance moves to the next slot once per frame, in step with
// ShadeBindings.nextSlot): a frame still in flight keeps reading the IDs it was encoded with, and the slot keeps its
// textures retained (and so alive and resident on that frame's encoders) until the ring comes back to it, by which time
// the backend has retired that frame (MetalEncoder keeps at most mcopt.metal.inFlight frames in flight, ring > that).
#define SHADE_RES_RING_MAX 8
static id<MTLBuffer> resourceBuffers[SHADE_RES_RING_MAX];
static id<MTLTexture> resourceSlots[SHADE_RES_RING_MAX][SHADE_RESOURCES];  // retained
static int resourceSlot;
#define resourceBuffer resourceBuffers[resourceSlot]
#define resourceTextures resourceSlots[resourceSlot]
#define SHADE_FROXEL_SLOT 21
#define SHADE_END_NOISE3D_SLOT 23
static id<MTLTexture> dummyTexture, dummyVolume;
static id<MTLTexture> shadeFallback(int index) {
	return (index == SHADE_FROXEL_SLOT || index == SHADE_END_NOISE3D_SLOT) ? dummyVolume : dummyTexture;
}
// Borrowed render-thread resources. Metal retains each texture when it is encoded.
id<MTLTexture> mc_gi_atmosphere(void) { return state && state->lutPipeline ? state->lut : nil; }
id<MTLTexture> mc_gi_cloud_dome(void) { return resourceTextures[13]; }
id<MTLTexture> mc_gi_cloud_shadow(void) { return resourceTextures[12]; }
id<MTLTexture> mc_shade_cloud_screen(void) { return resourceTextures[14]; }
id<MTLTexture> mc_shade_dummy(void) { return dummyTexture; }

ShadeState *mc_shade_new(Ctx *ctx) {
	@autoreleasepool {
		ShadeState *s = calloc(1, sizeof(ShadeState));
		MTLTextureDescriptor *td = [MTLTextureDescriptor new];
		td.textureType = MTLTextureType2DArray;
		td.pixelFormat = MTLPixelFormatDepth32Float;
		td.width = 1;
		td.height = 1;
		td.arrayLength = 2;
		td.storageMode = MTLStorageModePrivate;
		td.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
		s->dummyShadow = [ctx->device newTextureWithDescriptor:td];
		[td release];
		s->dummyShadow.label = @"mcopt shade: no shadow map";
		MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
		sd.minFilter = MTLSamplerMinMagFilterLinear;
		sd.magFilter = MTLSamplerMinMagFilterLinear;
		sd.mipFilter = MTLSamplerMipFilterNotMipmapped;
		sd.sAddressMode = MTLSamplerAddressModeClampToEdge;
		sd.tAddressMode = MTLSamplerAddressModeClampToEdge;
		sd.rAddressMode = MTLSamplerAddressModeClampToEdge;
		sd.compareFunction = MTLCompareFunctionGreaterEqual;  // reversed Z: lit when the receiver is at least as near the light
		s->compare = [ctx->device newSamplerStateWithDescriptor:sd];
		sd.compareFunction = MTLCompareFunctionNever;
		s->linear = [ctx->device newSamplerStateWithDescriptor:sd];
		[sd release];
		state = s;
		return s;
	}
}

id<MTLTexture> mc_shade_dummy_shadow(ShadeState *s) {
	return s->dummyShadow;
}

id<MTLSamplerState> mc_shade_compare_sampler(ShadeState *s) {
	return s->compare;
}

id<MTLTexture> mc_shade_lut_texture(ShadeState *s) {
	return s->lut;
}

void mc_shade_free(ShadeState *s) {
	if (!s) return;
	if (state == s) state = NULL;
	[s->dummyShadow release];
	[s->compare release];
	[s->linear release];
	[s->lut release];
	[s->lutPipeline release];
	free(s);
}

// Compiles the LUT pass (shade_common.metal + sky_lut.metal) and makes its width x height RGBA16Float target. 0 on success,
// else -1 with the compiler's message in err.
int mc_shade_lut_init(ShadeState *s, Ctx *ctx, const char *source, int width, int height, char *err, int errCap) {
	@autoreleasepool {
		// The texture first: if the pass fails to build, the shaders still get a valid (unused) texture at texture(17).
		if (!s->lut) {
			MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:width height:height mipmapped:NO];
			td.storageMode = MTLStorageModePrivate;
			td.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
			s->lut = [ctx->device newTextureWithDescriptor:td];
			s->lut.label = @"mcopt shade: sky LUT";
		}
		MTLCompileOptions *o = [[MTLCompileOptions new] autorelease];
		o.languageVersion = MTLLanguageVersion3_0;
		o.mathMode = mc_math();
		NSError *e = nil;
		id<MTLLibrary> lib = [ctx->device newLibraryWithSource:[NSString stringWithUTF8String:source] options:o error:&e];
		if (!lib) {
			snprintf(err, errCap, "%s", e.localizedDescription.UTF8String);
			return -1;
		}
		MTLRenderPipelineDescriptor *pd = [[MTLRenderPipelineDescriptor new] autorelease];
		pd.vertexFunction = [[lib newFunctionWithName:@"shade_lut_vs"] autorelease];
		pd.fragmentFunction = [[lib newFunctionWithName:@"shade_lut_fs"] autorelease];
		pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA16Float;
		id<MTLRenderPipelineState> pso = [ctx->device newRenderPipelineStateWithDescriptor:pd error:&e];
		[lib release];
		if (!pso) {
			snprintf(err, errCap, "%s", e.localizedDescription.UTF8String);
			return -1;
		}
		[s->lutPipeline release];
		s->lutPipeline = pso;
		return 0;
	}
}

// Renders the sky-view LUT from the current ShadeFrame, in its own encoder on the frame's command buffer (ending any open
// render encoder, which the backend reopens for its next pass), so everything encoded after it in this frame can read it.
void mc_shade_lut_render(Enc *enc, ShadeState *s) {
	if (!s->lutPipeline || !frameBuffer) return;
	@autoreleasepool {
		id<MTLCommandBuffer> cb = mc_frame_cmd(enc);
		MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
		rp.colorAttachments[0].texture = s->lut;
		rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
		rp.colorAttachments[0].storeAction = MTLStoreActionStore;
		id<MTLRenderCommandEncoder> r = [cb renderCommandEncoderWithDescriptor:rp];
		r.label = @"mcopt shade: sky LUT";
		[r setRenderPipelineState:s->lutPipeline];
		[r setFragmentBuffer:frameBuffer offset:frameOffset atIndex:16];
		// ShadeLook (the golden-hour sky gain); the ring slot always holds a packed one (defaults before the first frame)
		[r setFragmentBuffer:lookBuffer ? lookBuffer : frameBuffer offset:lookBuffer ? lookOffset : frameOffset + 1024 atIndex:17];
		[r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
		[r endEncoding];
	}
}

void mc_shade_set(id<MTLBuffer> frame, uint64_t offset, id<MTLTexture> shadow, id<MTLSamplerState> sampler) {
	frameBuffer = frame;
	frameOffset = offset;
	shadowMap = shadow;
	shadowSampler = sampler;
}

int mc_shade_bind_render(id<MTLRenderCommandEncoder> r);

// Binds the globals into enc's open render encoder (nothing when none is open or nothing is set yet).
static bool bindGiVolume;
void mc_water_bind_volume(id<MTLRenderCommandEncoder> r, id<MTLTexture> fallback);
void mc_shade_bind(Enc *enc) {
	if (mc_shade_bind_render(enc->render) && bindGiVolume) mc_water_bind_volume(enc->render, dummyVolume);
}

void mc_water_bind(Enc *enc);  // mcwater.m
void mc_dl_bind(Enc *enc);     // mcdynlight.m

// What ShadeBindings.bind binds, for an encoder the backend reopened by itself (each part binds nothing until it is set up).
static void reopenBind(Enc *enc) {
	mc_shade_bind(enc);
	mc_water_bind(enc);
	mc_dl_bind(enc);
}

// mcopt 0.3 port (ShadeBindings.init): from now on every pass the backend splits and reopens in the middle of its draws
// (mcopt's own terrain: its occlusion test, mc_tl_restart) gets the globals back before the next draw (mcmetal.m mc_reopen_hook).
void mc_shade_reopen_hook(int on, int giVariants) {
	// Compile-time capability, independent of whether tracing is currently running.
	bindGiVolume = on && giVariants;
	mc_reopen_hook = on ? reopenBind : NULL;
}

// (2.0.1 opt) deduplicate dummyTexture and never mark an active render-pass attachment as read-resident
static void useResources(id<MTLRenderCommandEncoder> r, MTLRenderStages stages, id<MTLTexture> skipTarget) {
	id<MTLResource> list[SHADE_RESOURCES];
	NSUInteger n = 0;
	BOOL dummyAdded = NO;
	for (int i = 0; i < SHADE_RESOURCES; i++) {
		id<MTLTexture> t = resourceTextures[i];
		if (!t) {
			t = shadeFallback(i);
			if (!t || (t == dummyTexture && dummyAdded)) continue;
			if (t == dummyTexture) dummyAdded = YES;
		}
		if (t == skipTarget) continue;
		list[n++] = t;
	}
	if (n) [r useResources:list count:n usage:MTLResourceUsageRead stages:stages];
}

// (dev, mcwater.m's depth dump) this frame's ShadeFrame bytes (1024), NULL before the first frame.
const void *mc_shade_frame_bytes(void) {
	return frameBuffer ? (const char *) frameBuffer.contents + frameOffset : NULL;
}

// The same for a render encoder of our own (post passes such as mcvl.m's): 1 if the globals were bound, 0 if not set yet.
int mc_shade_bind_render(id<MTLRenderCommandEncoder> r) {
	if (!r || !frameBuffer) return 0;
	[r setVertexBuffer:frameBuffer offset:frameOffset atIndex:16];
	[r setFragmentBuffer:frameBuffer offset:frameOffset atIndex:16];
	if (shadowMap) {
		[r setVertexTexture:shadowMap atIndex:16];
		[r setFragmentTexture:shadowMap atIndex:16];
	}
	if (shadowSampler) {
		[r setVertexSamplerState:shadowSampler atIndex:12];
		[r setFragmentSamplerState:shadowSampler atIndex:12];
	}
	if (state && state->lut) {
		[r setVertexTexture:state->lut atIndex:17];
		[r setFragmentTexture:state->lut atIndex:17];
		[r setVertexSamplerState:state->linear atIndex:13];
		[r setFragmentSamplerState:state->linear atIndex:13];
	}
	if (lookBuffer) {
		[r setVertexBuffer:lookBuffer offset:lookOffset atIndex:17];
		[r setFragmentBuffer:lookBuffer offset:lookOffset atIndex:17];
	}
	if (gpuBuffer) {
		[r setVertexBuffer:gpuBuffer offset:0 atIndex:18];
		[r setFragmentBuffer:gpuBuffer offset:0 atIndex:18];
	}
	if (resourceBuffer) {
		[r setVertexBuffer:resourceBuffer offset:0 atIndex:19];
		[r setFragmentBuffer:resourceBuffer offset:0 atIndex:19];
		useResources(r, MTLRenderStageVertex | MTLRenderStageFragment, nil);
		for (int i = 0; i < 2; i++) [r setFragmentTexture:(moonMaps[i] ?: dummyTexture) atIndex:40 + i];
	}
	if (meteorBuffer) [r setFragmentBuffer:meteorBuffer offset:meteorOffset atIndex:20];
	return 1;
}

// (2.0.1 opt) Minimal fragment-only bindings for cloud march/dome (ShadeFrame + skyLut only; avoids binding ShadeResources + 16 useResources)
void mc_shade_bind_sky_lut(id<MTLRenderCommandEncoder> r) {
	if (!r || !frameBuffer) return;
	[r setFragmentBuffer:frameBuffer offset:frameOffset atIndex:16];
	if (state && state->lut) {
		[r setFragmentTexture:state->lut atIndex:17];
		[r setFragmentSamplerState:state->linear atIndex:13];
	}
}

// (2.0.1 opt) Minimal fragment-only bindings for passes reading ShadeFrame, ShadeLook, ShadeGpu only (e.g. cloud_over)
void mc_shade_bind_frame_look_gpu(id<MTLRenderCommandEncoder> r) {
	if (!r || !frameBuffer) return;
	[r setFragmentBuffer:frameBuffer offset:frameOffset atIndex:16];
	if (lookBuffer) [r setFragmentBuffer:lookBuffer offset:lookOffset atIndex:17];
	if (gpuBuffer) [r setFragmentBuffer:gpuBuffer offset:0 atIndex:18];
}

// For a compute encoder of our own: ShadeFrame at buffer(16), ShadeLook 17, ShadeGpu 18 (device-writable for kernels that
// publish values, e.g. VL's canopy factor into ShadeGpu.scene.y), the shadow map at texture(16), the LUT at texture(17).
int mc_shade_bind_compute(id<MTLComputeCommandEncoder> c) {
	if (!c || !frameBuffer) return 0;
	[c setBuffer:frameBuffer offset:frameOffset atIndex:16];
	if (lookBuffer) [c setBuffer:lookBuffer offset:lookOffset atIndex:17];
	if (gpuBuffer) [c setBuffer:gpuBuffer offset:0 atIndex:18];
	if (shadowMap) [c setTexture:shadowMap atIndex:16];
	if (state && state->lut) [c setTexture:state->lut atIndex:17];
	return 1;
}

// ---- M2 ------------------------------------------------------------------------------------------------------------------

// The M2 globals: ShadeLook at look+lookOff, ShadeGpu (gpu), both bound by mc_shade_bind from now on. The first call also
// makes the ShadeResources argument buffer (every entry the dummy texture until mc_shade_resource sets it).
void mc_shade_set_m2(Ctx *ctx, id<MTLBuffer> look, uint64_t lookOff, id<MTLBuffer> gpu) {
	lookBuffer = look;
	lookOffset = lookOff;
	gpuBuffer = gpu;
	if (!resourceBuffer) {
		@autoreleasepool {
			MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:1 height:1 mipmapped:NO];
			td.storageMode = MTLStorageModePrivate;
			td.usage = MTLTextureUsageShaderRead;
			dummyTexture = [ctx->device newTextureWithDescriptor:td];
			dummyTexture.label = @"mcopt shade: dummy";
			// Slot 21 is texture3d even when the VL pass never runs. Match both its ID and its residency.
			td.textureType = MTLTextureType3D;
			td.depth = 1;
			dummyVolume = [ctx->device newTextureWithDescriptor:td];
			dummyVolume.label = @"mcopt shade: dummy volume";
			for (int k = 0; k < SHADE_RES_RING_MAX; k++) {
				resourceBuffers[k] = [ctx->device newBufferWithLength:SHADE_RESOURCES * 8 options:MTLResourceStorageModeShared];
				resourceBuffers[k].label = @"mcopt shade: ShadeResources";
				uint64_t *ids = resourceBuffers[k].contents;
				for (int i = 0; i < SHADE_RESOURCES; i++) ids[i] = shadeFallback(i).gpuResourceID._impl;
			}
		}
	}
}

// (shooting stars, meteor showers) ShadeMeteorBuf at buffer+off, bound at fragment buffer(20) by mc_shade_bind from now on.
void mc_shade_set_meteors(id<MTLBuffer> buffer, uint64_t off) {
	meteorBuffer = buffer;
	meteorOffset = off;
}

// ShadeResources entry index = texture (nil: the dummy), in this frame's ring slot only: frames already encoded keep theirs.
// Retained by the slot until the ring reuses it, so the caller may release its own reference right away.
void mc_shade_resource(int index, id<MTLTexture> texture) {
	if (!resourceBuffer || index < 0 || index >= SHADE_RESOURCES) return;
	if (resourceTextures[index] == texture) return;
	[texture retain];
	[resourceTextures[index] release];
	resourceTextures[index] = texture;
	((uint64_t *)resourceBuffer.contents)[index] = (texture ? texture : shadeFallback(index)).gpuResourceID._impl;
}

// (real moon map) which: 0 albedo, 1 normal; nil unbinds. Encoders already made keep their own reference.
void mc_shade_moon_map(int which, id<MTLTexture> texture) {
	if (which < 0 || which > 1 || moonMaps[which] == texture) return;
	[texture retain];
	[moonMaps[which] release];
	moonMaps[which] = texture;
}

// The next ShadeResources slot (ring of `ring` slots, 2..SHADE_RES_RING_MAX: more than the frames in flight), starting as a
// copy of the current one. Called once per frame before its first mc_shade_resource, in step with ShadeFrame's ring.
extern void mc_gipixel_clear_frame_guides(void);
void mc_shade_resources_advance(int ring) {
	mc_gipixel_clear_frame_guides();
	if (!resourceBuffers[0]) return;
	if (ring < 2) ring = 2;
	if (ring > SHADE_RES_RING_MAX) ring = SHADE_RES_RING_MAX;
	int from = resourceSlot, to = (resourceSlot + 1) % ring;
	for (int i = 0; i < SHADE_RESOURCES; i++) {
		id<MTLTexture> t = resourceSlots[from][i];
		[t retain];
		[resourceSlots[to][i] release];
		resourceSlots[to][i] = t;
	}
	memcpy(resourceBuffers[to].contents, resourceBuffers[from].contents, SHADE_RESOURCES * 8);
	resourceSlot = to;
}

// A library from MSL source (MSL 3.0, fast math). nil with the compiler's message in err.
id<MTLLibrary> mc_shade_library(Ctx *ctx, const char *source, char *err, int errCap) {
	@autoreleasepool {
		MTLCompileOptions *o = [[MTLCompileOptions new] autorelease];
		o.languageVersion = MTLLanguageVersion3_0;
		o.mathMode = mc_math();
		NSError *e = nil;
		id<MTLLibrary> lib = [ctx->device newLibraryWithSource:[NSString stringWithUTF8String:source] options:o error:&e];
		if (!lib) snprintf(err, errCap, "%s", e.localizedDescription.UTF8String);
		return lib;
	}
}

// A full-screen pipeline: vertex vs, fragment fs, one color attachment of format (MTLPixelFormat), no depth. blend: 0 none,
// 1 additive (one, one), 2 alpha (src alpha, one minus src alpha), 3 premultiplied (one, one minus src alpha).
id<MTLRenderPipelineState> mc_shade_pso(Ctx *ctx, id<MTLLibrary> lib, const char *vs, const char *fs, int format, int blend, char *err, int errCap) {
	@autoreleasepool {
		MTLRenderPipelineDescriptor *pd = [[MTLRenderPipelineDescriptor new] autorelease];
		pd.vertexFunction = [[lib newFunctionWithName:[NSString stringWithUTF8String:vs]] autorelease];
		pd.fragmentFunction = [[lib newFunctionWithName:[NSString stringWithUTF8String:fs]] autorelease];
		if (!pd.vertexFunction || !pd.fragmentFunction) {
			snprintf(err, errCap, "no function %s / %s", vs, fs);
			return nil;
		}
		pd.colorAttachments[0].pixelFormat = (MTLPixelFormat)format;
		// The joint mask pass also stores incident light alongside AO in the same draw.
		if (!strcmp(fs, "ssgi_fs")) pd.colorAttachments[1].pixelFormat = MTLPixelFormatRGBA16Float;
		if (blend) {
			MTLRenderPipelineColorAttachmentDescriptor *c = pd.colorAttachments[0];
			c.blendingEnabled = YES;
			c.sourceRGBBlendFactor = c.sourceAlphaBlendFactor = blend == 2 ? MTLBlendFactorSourceAlpha : MTLBlendFactorOne;
			c.destinationRGBBlendFactor = c.destinationAlphaBlendFactor = blend == 1 ? MTLBlendFactorOne : MTLBlendFactorOneMinusSourceAlpha;
		}
		NSError *e = nil;
		id<MTLRenderPipelineState> pso = [ctx->device newRenderPipelineStateWithDescriptor:pd error:&e];
		if (!pso) snprintf(err, errCap, "%s", e.localizedDescription.UTF8String);
		return pso;
	}
}

id<MTLComputePipelineState> mc_shade_cpso(Ctx *ctx, id<MTLLibrary> lib, const char *name, char *err, int errCap) {
	@autoreleasepool {
		id<MTLFunction> fn = [[lib newFunctionWithName:[NSString stringWithUTF8String:name]] autorelease];
		if (!fn) {
			snprintf(err, errCap, "no function %s", name);
			return nil;
		}
		NSError *e = nil;
		id<MTLComputePipelineState> pso = [ctx->device newComputePipelineStateWithFunction:fn error:&e];
		if (!pso) snprintf(err, errCap, "%s", e.localizedDescription.UTF8String);
		return pso;
	}
}

// A private 2D texture usable as a render target and sampled (compressible: no ShaderWrite); lossy: the lossy compression
// apple-gpu measured as ~2x cheaper for blurry intermediates (bloom). Packed float formats (RG11B10Float, RGB9E5Float) don't
// support lossy compression (texture descriptor validation aborts): they get the default lossless compression instead, as do
// GPUs before Apple8 (M1 class: lossy compression is Apple8+; audit idx 54).
id<MTLTexture> mc_shade_texture(Ctx *ctx, int format, int width, int height, int lossy, const char *label) {
	@autoreleasepool {
		MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:(MTLPixelFormat)format width:width height:height mipmapped:NO];
		td.storageMode = MTLStorageModePrivate;
		td.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
		if (lossy && [ctx->device supportsFamily:MTLGPUFamilyApple8] && format != MTLPixelFormatRG11B10Float && format != MTLPixelFormatRGB9E5Float) td.compressionType = MTLTextureCompressionTypeLossy;
		id<MTLTexture> t = [ctx->device newTextureWithDescriptor:td];
		if (t && label) t.label = [NSString stringWithUTF8String:label];
		return t;
	}
}

// (1.2.6, PBR) A sampled RGBA8 texture with mips mips that the CPU fills (mc_shade_texture_upload): the labPBR normal and
// specular atlases (ShadePbr). Shared storage: written once per resource reload, then only read.
id<MTLTexture> mc_shade_texture_cpu(Ctx *ctx, int width, int height, int mips, const char *label) {
	@autoreleasepool {
		MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:width height:height mipmapped:NO];
		td.mipmapLevelCount = mips < 1 ? 1 : mips;
		td.storageMode = MTLStorageModeShared;
		td.usage = MTLTextureUsageShaderRead;
		id<MTLTexture> t = [ctx->device newTextureWithDescriptor:td];
		if (t && label) t.label = [NSString stringWithUTF8String:label];
		return t;
	}
}

// Writes a w x h RGBA8 rectangle (rowBytes apart) at x, y of mip level mip.
void mc_shade_texture_upload(id<MTLTexture> t, int mip, int x, int y, int w, int h, const void *bytes, int rowBytes) {
	if (!t || !bytes || w <= 0 || h <= 0) return;
	[t replaceRegion:MTLRegionMake2D(x, y, w, h) mipmapLevel:mip withBytes:bytes bytesPerRow:rowBytes];
}

// Drops a texture made by mc_shade_texture or mc_shade_texture_cpu (the ShadeResources ring keeps its own reference while named).
void mc_shade_texture_release(id<MTLTexture> t) {
	[t release];
}

// (mcopt.shade.endStorm) A 64^3 tileable 3D fbm (RGBA8, R channel): the storm's world-anchored cloud density. A 2D noise
// sheared with height extruded its features into diagonal sheets ("wisps"); this has true vertical structure.
static inline uint32_t mcStormHash(int x, int y, int z, uint32_t salt) {
	uint32_t h = (uint32_t)x * 0x8da6b343u ^ (uint32_t)y * 0xd8163841u ^ (uint32_t)z * 0xcb1ab31fu ^ salt * 0x9e3779b9u;
	h ^= h >> 16; h *= 0x7feb352du; h ^= h >> 15; h *= 0x846ca68bu; h ^= h >> 16;
	return h & 0x00ffffffu;
}
static float mcStormValue3(int x, int y, int z, int period, uint32_t salt) {
	x = ((x % period) + period) % period; y = ((y % period) + period) % period; z = ((z % period) + period) % period;
	return (float)mcStormHash(x, y, z, salt) / 16777215.0f;
}
static float mcStormSample3(float x, float y, float z, int period, uint32_t salt) {
	float gx = floorf(x), gy = floorf(y), gz = floorf(z);
	int ix = (int)gx, iy = (int)gy, iz = (int)gz;
	float fx = x - gx, fy = y - gy, fz = z - gz;
	float ux = fx * fx * (3.0f - 2.0f * fx), uy = fy * fy * (3.0f - 2.0f * fy), uz = fz * fz * (3.0f - 2.0f * fz);
	float c000 = mcStormValue3(ix, iy, iz, period, salt), c100 = mcStormValue3(ix + 1, iy, iz, period, salt);
	float c010 = mcStormValue3(ix, iy + 1, iz, period, salt), c110 = mcStormValue3(ix + 1, iy + 1, iz, period, salt);
	float c001 = mcStormValue3(ix, iy, iz + 1, period, salt), c101 = mcStormValue3(ix + 1, iy, iz + 1, period, salt);
	float c011 = mcStormValue3(ix, iy + 1, iz + 1, period, salt), c111 = mcStormValue3(ix + 1, iy + 1, iz + 1, period, salt);
	float a = c000 + (c100 - c000) * ux, b = c010 + (c110 - c010) * ux;
	float c = c001 + (c101 - c001) * ux, d = c011 + (c111 - c011) * ux;
	float e = a + (b - a) * uy, f = c + (d - c) * uy;
	return e + (f - e) * uz;
}
id<MTLTexture> mc_shade_noise3d(Ctx *ctx) {
	@autoreleasepool {
		if (!ctx || !ctx->device) return nil;
		const int N = 64;
		MTLTextureDescriptor *td = [[MTLTextureDescriptor new] autorelease];
		td.textureType = MTLTextureType3D;
		td.pixelFormat = MTLPixelFormatRGBA8Unorm;
		td.width = td.height = td.depth = N;
		td.mipmapLevelCount = 1;
		td.storageMode = MTLStorageModeShared;
		td.usage = MTLTextureUsageShaderRead;
		id<MTLTexture> t = [ctx->device newTextureWithDescriptor:td];
		if (!t) return nil;
		t.label = @"mcopt shade: End storm noise 3D";
		uint8_t *bytes = (uint8_t *)malloc((size_t)N * N * N * 4);
		if (!bytes) return t;
		for (int z = 0; z < N; z++) for (int y = 0; y < N; y++) for (int x = 0; x < N; x++) {
			float fx = ((float)x + 0.5f) / N, fy = ((float)y + 0.5f) / N, fz = ((float)z + 0.5f) / N;
			// R: dense cloud field (4 octaves); G: independent 2-octave field for the eye boundary, so a clear gap in the
			// clouds never also pulls the storm's inner wall inward (that correlation punched see-through holes).
			float sr = 0.0f, sg = 0.0f, amp = 0.5f;
			int period = 4;
			for (int o = 0; o < 4; o++) {
				sr += amp * mcStormSample3(fx * period, fy * period, fz * period, period, 0x51a7u + (uint32_t)o * 977u);
				amp *= 0.5f; period *= 2;
			}
			amp = 0.5f; period = 4;
			for (int o = 0; o < 2; o++) {
				sg += amp * mcStormSample3(fx * period, fy * period, fz * period, period, 0x9e37u + (uint32_t)o * 613u);
				amp *= 0.5f; period *= 2;
			}
			float vr = (sr / 0.9375f - 0.5f) * 1.9f + 0.5f, vg = (sg / 0.75f - 0.5f) * 1.9f + 0.5f;
			vr = vr < 0.0f ? 0.0f : vr > 1.0f ? 1.0f : vr; vg = vg < 0.0f ? 0.0f : vg > 1.0f ? 1.0f : vg;
			size_t i = (((size_t)z * N + y) * N + x) * 4;
			bytes[i] = (uint8_t)(vr * 255.0f + 0.5f); bytes[i + 1] = (uint8_t)(vg * 255.0f + 0.5f); bytes[i + 2] = 0; bytes[i + 3] = 255;
		}
		[t replaceRegion:MTLRegionMake3D(0, 0, 0, N, N, N) mipmapLevel:0 slice:0 withBytes:bytes bytesPerRow:N * 4 bytesPerImage:N * N * 4];
		free(bytes);
		return t;
	}
}

// A shared buffer of size bytes, zeroed.
id<MTLBuffer> mc_shade_buffer(Ctx *ctx, uint64_t size) {
	id<MTLBuffer> b = [ctx->device newBufferWithLength:size options:MTLResourceStorageModeShared];
	memset(b.contents, 0, size);
	return b;
}

static void bindGlobalsRender(id<MTLRenderCommandEncoder> r, id<MTLTexture> skipTarget) {
	if (frameBuffer) [r setFragmentBuffer:frameBuffer offset:frameOffset atIndex:16];
	if (lookBuffer) [r setFragmentBuffer:lookBuffer offset:lookOffset atIndex:17];
	if (gpuBuffer) [r setFragmentBuffer:gpuBuffer offset:0 atIndex:18];
	if (resourceBuffer) {
		[r setFragmentBuffer:resourceBuffer offset:0 atIndex:19];
		useResources(r, MTLRenderStageFragment, skipTarget);
	}
	if (state && state->lut) {
		[r setFragmentTexture:state->lut atIndex:17];
		[r setFragmentSamplerState:state->linear atIndex:13];
	}
	if (shadowMap) [r setFragmentTexture:shadowMap atIndex:16];
	if (shadowSampler) [r setFragmentSamplerState:shadowSampler atIndex:12];
}

static void encodeFullscreenPass(Enc *enc, id<MTLRenderPipelineState> pso, id<MTLTexture> target, int load, id<MTLTexture> const *textures, int count,
                                 const void *bytes, int length, int bindMode, const char *label) {
	if (!pso || !target) return;
	@autoreleasepool {
		id<MTLCommandBuffer> cb = mc_frame_cmd(enc);
		MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
		rp.colorAttachments[0].texture = target;
		rp.colorAttachments[0].loadAction = load == 1 ? MTLLoadActionLoad : load == 2 ? MTLLoadActionClear : MTLLoadActionDontCare;
		rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
		rp.colorAttachments[0].storeAction = MTLStoreActionStore;
		if (enc->samples && enc->sampleCount + 4 <= (int) enc->samples.sampleCount) { // -Dmcopt.metal.trace: profiled like the game's encoders
			MTLRenderPassSampleBufferAttachmentDescriptor *s = rp.sampleBufferAttachments[0];
			s.sampleBuffer = enc->samples;
			s.startOfVertexSampleIndex = enc->sampleCount;
			s.endOfVertexSampleIndex = enc->sampleCount + 1;
			s.startOfFragmentSampleIndex = enc->sampleCount + 2;
			s.endOfFragmentSampleIndex = enc->sampleCount + 3;
			enc->sampleCount += 4;
		}
		id<MTLRenderCommandEncoder> r = [cb renderCommandEncoderWithDescriptor:rp];
		if (label) r.label = [NSString stringWithUTF8String:label];
		[r setRenderPipelineState:pso];
		if (bindMode == 2) bindGlobalsRender(r, target);
		else if (bindMode == 1 && gpuBuffer) [r setFragmentBuffer:gpuBuffer offset:0 atIndex:18];
		for (int i = 0; i < count; i++) if (textures[i]) [r setFragmentTexture:textures[i] atIndex:i];
		if (bytes && length > 0) [r setFragmentBytes:bytes length:length atIndex:0];
		[r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
		[r endEncoding];
	}
}

// CORTAO writes the packed surface mips in one dispatch. The ray masks (kind 1) and the contact shadow (2, R8) need a single level.
id<MTLTexture> mc_shade_ao_texture(Ctx *ctx, int w, int h, int kind) {
	@autoreleasepool {
		MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:kind == 2 ? MTLPixelFormatR8Unorm : MTLPixelFormatR32Uint
			width:w height:h mipmapped:NO];
		td.storageMode = MTLStorageModePrivate;
		td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
		if (!kind) td.mipmapLevelCount = MIN(w, h) >= 4 ? 3 : 1;
		id<MTLTexture> t = [ctx->device newTextureWithDescriptor:td];
		t.label = kind == 2 ? @"mcopt shade: contact shadow" : kind ? @"mcopt shade: CORTAO masks" : @"mcopt shade: CORTAO surface";
		return t;
	}
}

// executeSolid and classic transparency can share a logical pass. Store opaque depth and restore
// the attachments for subsequent draws, just as for the opaque GI resolve.
int mc_shade_ao(Enc *enc, id<MTLRenderPipelineState> pipeline, id<MTLTexture> target, id<MTLTexture> scene, id<MTLTexture> depth,
                id<MTLTexture> dhDepth, id<MTLTexture> history, id<MTLComputePipelineState> pre, id<MTLTexture> data,
                id<MTLComputePipelineState> bake, id<MTLTexture> table,
                id<MTLTexture> light, id<MTLTexture> previousLight,
                id<MTLRenderPipelineState> filter, id<MTLTexture> filtered,
                id<MTLComputePipelineState> march, id<MTLTexture> marched,
                id<MTLComputePipelineState> smooth, id<MTLTexture> contact, const void *params, int size) {
	@autoreleasepool {
		// mc_frame_cmd ends the encoder. Only split the current HDR world pass with readable opaque depth.
		// (the TAA's particle mask, an R8 second colour in Main / Solid, rides along: mc_render_reopen restores every colour)
		bool maskOnly = enc && enc->colorCount == 2 && enc->colors[1] && enc->colors[1].pixelFormat == MTLPixelFormatR8Unorm;
		if (!enc || mc_tl_restart_ok(enc) != 0 || (enc->colorCount != 1 && !maskOnly) || enc->colors[0] != scene ||
		    enc->depth != depth || depth.textureType != MTLTextureType2D || !(depth.usage & MTLTextureUsageShaderRead)) return 0;
		// AoParams.size.xy (ShadeAo.render): full-resolution live DRS rectangle after the two matrices.
		if (!pipeline || !target || !params || size < 160) return 0;
		float live[2];
		memcpy(live, (const char *)params + 128, sizeof live);
		if (!(live[0] > 0.0f && live[1] > 0.0f) || !isfinite(live[0]) || !isfinite(live[1])) return 0;
		NSUInteger w = ((NSUInteger)live[0] + 1) / 2, h = ((NSUInteger)live[1] + 1) / 2;
		if (!w || !h || w > target.width || h > target.height) return 0;
		if (pre && (!data || !table || w > data.width || h > data.height)) return 0;
		if (light && (!previousLight || !gpuBuffer || !(scene.usage & MTLTextureUsageShaderRead) ||
		              light.width != target.width || light.height != target.height)) return 0;
		if (march && (!pre || !marched || !smooth || !contact || size < 176 || contact.width != target.width || contact.height != target.height ||
		              marched.width != target.width || marched.height != target.height)) return 0; // ContactParams
		if (filter && (!light || !filtered || filtered.width != target.width || filtered.height != target.height)) return 0;
		id<MTLCommandBuffer> cb = mc_frame_cmd(enc);
		if (pre) {
			id<MTLComputeCommandEncoder> c = [cb computeCommandEncoder];
			c.label = @"mcopt shade: CORTAO prepass";
			if (bake) {
				[c setComputePipelineState:bake];
				[c setTexture:table atIndex:0];
				[c dispatchThreads:MTLSizeMake(table.width, table.height, 1) threadsPerThreadgroup:MTLSizeMake(8,8,1)];
			}
			[c setComputePipelineState:pre];
			[c setTexture:depth atIndex:0];
			[c setTexture:data atIndex:1];
			if (dhDepth) [c setTexture:dhDepth atIndex:2];
			[c setBytes:params length:size atIndex:0];
			// coLoss reaches 48 texels beyond a receiver. Include every possible 4x4 representative of
			// that footprint so aoPlane writes the same empty border through mip 2 after a scale change.
			NSUInteger pw = MIN(data.width, (w + 48 + 3) & ~(NSUInteger)3);
			NSUInteger ph = MIN(data.height, (h + 48 + 3) & ~(NSUInteger)3);
			[c dispatchThreads:MTLSizeMake(pw, ph, 1) threadsPerThreadgroup:MTLSizeMake(8,8,1)];
			if (march) {
				// Past the live rectangle the surface is empty and both write 1, which a reader's linear tap may touch.
				MTLSize live = MTLSizeMake(MIN(target.width, w + 2), MIN(target.height, h + 2), 1);
				[c setComputePipelineState:march];
				[c setTexture:data atIndex:0];
				[c setTexture:marched atIndex:1];
				[c dispatchThreads:live threadsPerThreadgroup:MTLSizeMake(8,8,1)];
				[c setComputePipelineState:smooth];
				[c setTexture:contact atIndex:2];
				[c dispatchThreads:live threadsPerThreadgroup:MTLSizeMake(8,8,1)];
			}
			[c endEncoding];
		}
		// aoHistory/ssgiHistory clamp to the previous live rectangle. Above 4095 world pixels terrain_own's
		// UNORM12 scale can round its edge up. Clear that narrow guard to the old empty result ((1,0) / (0,0,0,0))
		// without shading any extra pixels or changing the history textures' dimensions.
		NSUInteger storeW = MIN(target.width, w + (target.width + 2047) / 4095);
		NSUInteger storeH = MIN(target.height, h + (target.height + 2047) / 4095);
		bool clearGuard = storeW > w || storeH > h;
		MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
		rp.renderTargetWidth = storeW;
		rp.renderTargetHeight = storeH;
		rp.colorAttachments[0].texture = target;
		rp.colorAttachments[0].loadAction = clearGuard ? MTLLoadActionClear : MTLLoadActionDontCare;
		rp.colorAttachments[0].clearColor = MTLClearColorMake(1, 0, 0, 0);
		rp.colorAttachments[0].storeAction = MTLStoreActionStore;
		if (light) {
			rp.colorAttachments[1].texture = light;
			rp.colorAttachments[1].loadAction = clearGuard ? MTLLoadActionClear : MTLLoadActionDontCare;
			rp.colorAttachments[1].clearColor = MTLClearColorMake(0, 0, 0, 0);
			rp.colorAttachments[1].storeAction = MTLStoreActionStore;
		}
		if (enc->samples && enc->sampleCount + 4 <= (int)enc->samples.sampleCount) {
			MTLRenderPassSampleBufferAttachmentDescriptor *s = rp.sampleBufferAttachments[0];
			s.sampleBuffer = enc->samples;
			s.startOfVertexSampleIndex = enc->sampleCount++;
			s.endOfVertexSampleIndex = enc->sampleCount++;
			s.startOfFragmentSampleIndex = enc->sampleCount++;
			s.endOfFragmentSampleIndex = enc->sampleCount++;
		}
		id<MTLRenderCommandEncoder> r = [cb renderCommandEncoderWithDescriptor:rp];
		r.label = light ? @"mcopt shade: AO + SSGI" : @"mcopt shade: AO";
		[r setViewport:(MTLViewport){0, 0, w, h, 0, 1}];
		[r setRenderPipelineState:pipeline];
		[r setFragmentBytes:params length:size atIndex:0];
		[r setFragmentTexture:pre ? data : depth atIndex:0];
		[r setFragmentTexture:history atIndex:1];
		if (pre) [r setFragmentTexture:table atIndex:2];
		if (light) {
			[r setFragmentBuffer:gpuBuffer offset:0 atIndex:18];
			[r setFragmentTexture:scene atIndex:3];
			[r setFragmentTexture:previousLight atIndex:4];
		}
		[r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
		[r endEncoding];
		if (filter) {
			MTLRenderPassDescriptor *frp = [MTLRenderPassDescriptor renderPassDescriptor];
			frp.renderTargetWidth = storeW;
			frp.renderTargetHeight = storeH;
			frp.colorAttachments[0].texture = filtered;
			frp.colorAttachments[0].loadAction = clearGuard ? MTLLoadActionClear : MTLLoadActionDontCare;
			frp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
			frp.colorAttachments[0].storeAction = MTLStoreActionStore;
			if (enc->samples && enc->sampleCount + 4 <= (int)enc->samples.sampleCount) {
				MTLRenderPassSampleBufferAttachmentDescriptor *s = frp.sampleBufferAttachments[0];
				s.sampleBuffer = enc->samples;
				s.startOfVertexSampleIndex = enc->sampleCount++;
				s.endOfVertexSampleIndex = enc->sampleCount++;
				s.startOfFragmentSampleIndex = enc->sampleCount++;
				s.endOfFragmentSampleIndex = enc->sampleCount++;
			}
			id<MTLRenderCommandEncoder> fr = [cb renderCommandEncoderWithDescriptor:frp];
			fr.label = @"mcopt shade: SSGI filter";
			[fr setViewport:(MTLViewport){0, 0, w, h, 0, 1}];
			[fr setRenderPipelineState:filter];
			[fr setFragmentBytes:params length:size atIndex:0];
			[fr setFragmentTexture:light atIndex:0];
			[fr setFragmentTexture:target atIndex:1];
			[fr drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
			[fr endEncoding];
		}
		mc_reopen_why = "after AO";
		mc_render_reopen(enc);
		return 1;
	}
}

void mc_shade_pass(Enc *enc, id<MTLRenderPipelineState> pso, id<MTLTexture> target, int load, id<MTLTexture> const *textures, int count,
                   const void *bytes, int length, const char *label) {
	encodeFullscreenPass(enc, pso, target, load, textures, count, bytes, length, 2, label);
}

// (2.0.1 opt) Bare fullscreen pass without ShadeResources / global bindings (bindGpu=1 binds ShadeGpu at buffer 18 only, e.g. bloom_down0)
void mc_shade_pass_plain(Enc *enc, id<MTLRenderPipelineState> pso, id<MTLTexture> target, int load, id<MTLTexture> const *textures, int count,
                         const void *bytes, int length, int bindGpu, const char *label) {
	encodeFullscreenPass(enc, pso, target, load, textures, count, bytes, length, bindGpu ? 1 : 0, label);
}

// (2.0.1 opt) Fuses shade_histogram (2x2 rotating strided grid) and shade_exposure into ONE serial compute encoder
void mc_shade_exposure_run(Enc *enc, id<MTLComputePipelineState> histPso, id<MTLComputePipelineState> expPso, id<MTLTexture> histTex) {
	if (!expPso) return;
	@autoreleasepool {
		id<MTLCommandBuffer> cb = mc_frame_cmd(enc);
		id<MTLComputeCommandEncoder> c = [cb computeCommandEncoder];
		c.label = @"mcopt shade: histogram + exposure";
		if (lookBuffer) [c setBuffer:lookBuffer offset:lookOffset atIndex:17];
		if (gpuBuffer) [c setBuffer:gpuBuffer offset:0 atIndex:18];
		if (histPso && histTex) {
			int gw = ((int) histTex.width + 1) / 2;
			int gh = ((int) histTex.height + 1) / 2;
			[c setComputePipelineState:histPso];
			[c setTexture:histTex atIndex:0];
			[c dispatchThreads:MTLSizeMake((NSUInteger) gw, (NSUInteger) gh, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
		}
		[c setComputePipelineState:expPso];
		[c dispatchThreads:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
		[c endEncoding];
	}
}

// A compute dispatch of width x height threads (threadgroups of tw x th) on the frame's command buffer: textures at
// texture(0..count-1), bytes at buffer(0), ShadeLook at buffer(17), ShadeGpu at buffer(18) (read-write), ShadeFrame at 16.
void mc_shade_dispatch(Enc *enc, id<MTLComputePipelineState> pso, int width, int height, int tw, int th, id<MTLTexture> const *textures, int count,
                       const void *bytes, int length, const char *label) {
	if (!pso) return;
	@autoreleasepool {
		id<MTLCommandBuffer> cb = mc_frame_cmd(enc);
		id<MTLComputeCommandEncoder> c = [cb computeCommandEncoder];
		if (label) c.label = [NSString stringWithUTF8String:label];
		[c setComputePipelineState:pso];
		if (frameBuffer) [c setBuffer:frameBuffer offset:frameOffset atIndex:16];
		if (lookBuffer) [c setBuffer:lookBuffer offset:lookOffset atIndex:17];
		if (gpuBuffer) [c setBuffer:gpuBuffer offset:0 atIndex:18];
		for (int i = 0; i < count; i++) if (textures[i]) [c setTexture:textures[i] atIndex:i];
		if (bytes && length > 0) [c setBytes:bytes length:length atIndex:0];
		[c dispatchThreads:MTLSizeMake(width, height, 1) threadsPerThreadgroup:MTLSizeMake(tw, th, 1)];
		[c endEncoding];
	}
}

// Renders a full-screen pass right away on a command buffer of its own and waits (one-time bakes at setup).
void mc_shade_bake(Ctx *ctx, id<MTLRenderPipelineState> pso, id<MTLTexture> target) {
	@autoreleasepool {
		id<MTLCommandBuffer> cb = [ctx->queue commandBuffer];
		MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
		rp.colorAttachments[0].texture = target;
		rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
		rp.colorAttachments[0].storeAction = MTLStoreActionStore;
		id<MTLRenderCommandEncoder> r = [cb renderCommandEncoderWithDescriptor:rp];
		r.label = @"mcopt shade: bake";
		[r setRenderPipelineState:pso];
		[r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
		[r endEncoding];
		[cb commit];
		[cb waitUntilCompleted];
	}
}

int mc_shade_texture_width(id<MTLTexture> t) { return t ? (int)t.width : 0; }
int mc_shade_texture_height(id<MTLTexture> t) { return t ? (int)t.height : 0; }
int mc_shade_texture_format(id<MTLTexture> t) { return t ? (int)t.pixelFormat : 0; }
