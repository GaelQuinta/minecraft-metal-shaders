// Copyright 2026 mcopt-shade contributors
//
// Licensed under the Apache License, Version 2.0 (the "License"); you may not use this file except in compliance with the
// License. You may obtain a copy of the License at http://www.apache.org/licenses/LICENSE-2.0. Unless required by applicable
// law or agreed to in writing, software distributed under the License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES
// OR CONDITIONS OF ANY KIND, either express or implied. See the License for the specific language governing permissions and
// limitations under the License.
//
// Native shading's water module (-Dmcopt.shade=true, mcopt.shade.water; Java side mcopt.metal.shade.water.ShadeWater,
// shader side resources/mcopt/shade/water.metal). Two jobs:
//
//  1. The scene copy (bible hook H6): when the main pass switches to Sodium's translucent terrain, the open render encoder
//     is ended (its attachments stored), colour attachment 0 and the depth attachment are copied with one blit encoder
//     into textures of the same format and size (private, ShaderRead only, so they stay losslessly compressed), and the
//     pass is reopened on the same attachments with their contents loaded back. The water draws that follow read what
//     is behind and around them (refraction, absorption, foam, screen-space reflections) from the copies.
//  2. The bindings, fragment stage only, on every render encoder native shading binds (ShadeBindings.bind):
//       texture(18)  sceneCopy  texture2d<half>  the copy of colour attachment 0 (a 1x1 dummy until the first capture)
//       texture(19)  depthCopy  depth2d<float>   the copy of the depth attachment (a 1x1 dummy until the first capture)
//       texture(44)  (WaterWake) the player's wake, RGBA16F (only while params.wake[0] > 0)
//       buffer(23)   ShadeWaterParams (192 bytes, setFragmentBytes): this frame's water sprite rectangles and state; its
//                    state.x is 1 only after this frame's capture, so shaders never trust last frame's copies.
//       texture(29)  (2026-11-06, water.metal SHADE_WATER_RHIST; only while its code is compiled in: params.rhist.w > 0) the
//                    reflection's own history last frame wrote (RGBA16F, the world target's size), texture(30) this frame's
//                    (written by the water's fragments: ShaderWrite). The two swap roles once per frame (mc_water_params).
//     Slots: the bible reserves texture(17-19) for pass-local inputs (17 is M1's sky LUT); buffer 23 is free in every
//     pipeline that binds shade globals (far terrain's own pipelines use 22-28 but rebind shade after drawing).
// Manual retain/release (the dylib builds with -fno-objc-arc), like the other files.
#import "mcmetal.h"

const void *mc_shade_frame_bytes(void);
int mc_shade_bind_compute(id<MTLComputeCommandEncoder> c); // mcshade.m: ShadeFrame at buffer(16) (ShadeLook 17, ShadeGpu 18)
int mc_shade_bind_render(id<MTLRenderCommandEncoder> r); // mcshade.m: the shade globals (ShadeFrame at buffer(16)) on an encoder of our own

typedef struct {
	float still[4];  // atlas uv rectangle (u0, v0, u1, v1) of minecraft:block/water_still
	float flow[4];   // the same for minecraft:block/water_flow
	float state[4];  // x copies valid this frame (0/1), y water surface height above the eye (camera-relative y, under water), z wetness, w 0
	float tune[4];   // x wave strength, y SSR max distance (blocks), z reflection strength, w caustic strength
	float swell[4];  // (2026-11-02, water round 1) the swell: strength, masking k, crest glow, Fresnel share
	float swell2[4]; // x open-water map's outer-ring mean (< 0: no map), y reserved, z calm, w ripple
	float swell3[4]; // x the swell's share in the mirrored images' direction, y the glint's glitter, zw reserved
	float rhist[4];  // (2026-11-06) the reflection history: x weight (0 = off), y last frame's valid (set here), z this frame's tag (here), w box (> 0: compiled in)
	float mirror[4]; // (2026-11-06) x the ripple-aware mirror normal's strength, y the reflection filter, z the panorama, w (1.2.8) the caustics' gain from above
	float far[4];    // (1.2.9) the far water: x its distance (0 = off), y the near draw's fade band
	float drift[4];  // (2026-12-10) a current's drift (ShadeWater.drift): x the shown layer's distance (blocks), y the next layer's further on, z / w their weights
	float wake[4];   // (WaterWake) x the player's wake strength (0 = the sim isn't running: slot 44 unused), y 1 / the grid's size in blocks, zw the eye from the grid's corner
} WaterParams;

typedef struct {
	id<MTLTexture> color, depth;            // the copies (recreated when the attachments' size or format change)
	id<MTLTexture> dummyColor, dummyDepth;  // bound until the first capture
	id<MTLTexture> wake;                    // (WaterWake) the player's wake sim's current state, owned by Java (ShadeRender.texture); retained here
	id<MTLTexture> waves;                   // the baked wave field (RGBA16F 512^2 or 1024^2 by preset, mipmapped), rendered by ShadeWater.bake
	id<MTLTexture> detail;                  // M2.1: the fine-ripple layer (same format, the waves baked faster), texture(22)
	id<MTLTexture> swell;                   // (2.0.1 opt) baked sea swell (RGBA16F 256^2, mipmapped), published as ShadeResources.waterSwell (15)
	int detailBaked, swellBaked, swellValid; // detail / swell rendered this frame; swellValid persists across 2-frame cadence
	id<MTLTexture> hz, dummyHz;             // the SSR march's half-size nearest depth (R32F reversed-Z), made after each copy
	id<MTLRenderPipelineState> hzPso;       // water.metal shade_water_hz_fs (set by ShadeWater; no coarse depth without it)
	// (1.2.7 candidate 8, SHADE_SSR_HIER) the exact march's depth pyramid instead: one RG16F texture (nearest and farthest reversed-Z
	// per 16x16 and per 128x128 pixel block of the depth copy; layout: water.metal ShadeSsrPyrBuild), bound at
	// texture(21) in hz's place. pyrTop: the plain 8-pixel blocks; pyrFar: the 128-pixel blocks before they are copied into pyr.
	id<MTLTexture> pyr, pyrTop, pyrFar;
	id<MTLRenderPipelineState> pyrPso, pyr2Pso; // water.metal shade_water_pyr_fs / shade_water_pyr2_fs (set by ShadeWater in that mode)
	WaterParams params;
	int captures;
	// (2026-11-06, SHADE_WATER_RHIST) the reflection history's ping-pong pair (made at the first capture with params.rhist.x > 0,
	// remade when the world target's size changes), which one this frame writes, and whether a capture (= water drawing with it)
	// happened this frame / last frame. dummyRh: a 1x1 writable stand-in for texture(30) before the pair exists.
	id<MTLTexture> rh[2], dummyRh;
	int rhCur, rhCaptured;
	int dev; // (1.2.9 pricing, ShadeWater.frame: state.x as Java sends it) bit 0: no depth pyramid (-Dmcopt.shade.water.devNoPyr)
	// (2026-12-25, mcopt.shade.water.mirror) the mirrored scene's depth map for the surface seen from below (water.metal
	// shade_water_mirror: its layout), made after each copy while the camera is under water; fragment buffer(21). mirrorWant: the
	// key as Java sent it this frame (far.z's 4096s, which only a capture that made the map puts back). dummyMirror: bound before.
	id<MTLBuffer> mirror, dummyMirror;
	id<MTLComputePipelineState> mirrorPso, mirrorClosePso;
	int mirrorWant;
	float farZ; // (far.z without them)
} WaterState;

// The one state mc_water_bind binds from (set by mc_water_new).
static WaterState *water;

WaterState *mc_water_new(Ctx *ctx) {
	@autoreleasepool {
		WaterState *s = calloc(1, sizeof(WaterState));
		MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:1 height:1 mipmapped:NO];
		td.storageMode = MTLStorageModePrivate;
		td.usage = MTLTextureUsageShaderRead;
		s->dummyColor = [ctx->device newTextureWithDescriptor:td];
		s->dummyColor.label = @"mcopt shade water: no scene copy";
		td.pixelFormat = MTLPixelFormatDepth32Float;
		s->dummyDepth = [ctx->device newTextureWithDescriptor:td];
		s->dummyDepth.label = @"mcopt shade water: no depth copy";
		td.pixelFormat = MTLPixelFormatR32Float;
		td.storageMode = MTLStorageModeShared;
		s->dummyHz = [ctx->device newTextureWithDescriptor:td];
		float zero = 0.0f; // reads as sky: SSR finds nothing
		[s->dummyHz replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:&zero bytesPerRow:4];
		s->dummyHz.label = @"mcopt shade water: no coarse depth";
		td.pixelFormat = MTLPixelFormatRGBA16Float;
		td.storageMode = MTLStorageModePrivate;
		td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
		s->dummyRh = [ctx->device newTextureWithDescriptor:td];
		s->dummyRh.label = @"mcopt shade water: no reflection history";
		s->dummyMirror = [ctx->device newBufferWithLength:16 options:MTLResourceStorageModePrivate];
		s->dummyMirror.label = @"mcopt shade water: no mirror map";
		water = s;
		return s;
	}
}

void mc_water_free(WaterState *s) {
	if (!s) return;
	if (water == s) water = NULL;
	[s->color release];
	[s->depth release];
	[s->dummyColor release];
	[s->dummyDepth release];
	[s->wake release];
	[s->waves release];
	[s->detail release];
	[s->swell release];
	[s->hz release];
	[s->dummyHz release];
	[s->hzPso release];
	[s->pyr release];
	[s->pyrTop release];
	[s->pyrFar release];
	[s->pyrPso release];
	[s->pyr2Pso release];
	[s->rh[0] release];
	[s->rh[1] release];
	[s->dummyRh release];
	[s->mirror release];
	[s->dummyMirror release];
	[s->mirrorPso release];
	[s->mirrorClosePso release];
	free(s);
}

// This frame's parameters (48 floats, including far, drift and wake). state.x (copies valid) is cleared until the
// capture. Called once per frame, before anything draws: the reflection history's pair swaps roles here (rhist.y: what is now last
// frame's was written by a capture last frame; rhist.z: the tag this frame's texels get, the opposite of last frame's).
void mc_water_params(WaterState *s, const float *p) {
	memcpy(&s->params, p, sizeof(WaterParams));
	s->dev = (int) s->params.state[0];
	s->params.state[0] = 0.0f;
	s->mirrorWant = (int) s->params.far[2] >> 12;
	s->params.far[2] -= 4096.0f * s->mirrorWant;
	s->farZ = s->params.far[2];
	if (s->mirrorWant == 3) { // (dev pricing: no reflection from below at all; no map either)
		s->params.far[2] += 4096.0f * 3.0f;
		s->mirrorWant = 0;
	}
	// WaterFrame passes zero surface height above water. Drop the full-resolution map before
	// binding this frame's dummy. Previously submitted command buffers retain their own references.
	if (s->mirror && (!s->mirrorWant || s->params.state[1] <= 0.0f || s->params.tune[1] <= 0.0f)) {
		[s->mirror release];
		s->mirror = nil;
	}
	s->rhCur ^= 1;
	s->params.rhist[1] = s->rhCaptured && s->rh[0] && s->rh[1] ? 1.0f : 0.0f;
	s->params.rhist[2] = s->rhCur ? 1.0f : -1.0f;
	s->rhCaptured = 0;
}

// (2026-11-06) the reflection history's pair at the world target's size (ShaderRead | ShaderWrite, private; not compressible, which
// the fragment writes rule out anyway); 1 when it was (re)made: nothing in it is last frame's then.
static int rhistTargets(Ctx *ctx, WaterState *s, NSUInteger w, NSUInteger h) {
	if (s->rh[0] && s->rh[1] && s->rh[0].width == w && s->rh[0].height == h) return 0;
	MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:w height:h mipmapped:NO];
	td.storageMode = MTLStorageModePrivate;
	td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget; // (RenderTarget: the clear when new)
	for (int i = 0; i < 2; i++) {
		[s->rh[i] release];
		s->rh[i] = [ctx->device newTextureWithDescriptor:td];
		s->rh[i].label = i ? @"mcopt shade water: reflection history B" : @"mcopt shade water: reflection history A";
	}
	return 1;
}

static id<MTLTexture> copyTarget(Ctx *ctx, id<MTLTexture> old, id<MTLTexture> like, NSString *label) {
	if (old && old.width == like.width && old.height == like.height && old.pixelFormat == like.pixelFormat) return old;
	[old release];
	MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:like.pixelFormat width:like.width height:like.height mipmapped:NO];
	td.storageMode = MTLStorageModePrivate;
	td.usage = MTLTextureUsageShaderRead;  // no ShaderWrite / PixelFormatView: keeps lossless compression
	id<MTLTexture> t = [ctx->device newTextureWithDescriptor:td];
	t.label = label;
	return t;
}

// Binds the copies (or the dummies) and the parameters into enc's open render encoder, fragment stage.
extern id<MTLTexture> mc_gipixel_water_light(void);
id<MTLTexture> mc_water_gi_light(void) {
	return water && water->params.state[0] > 0.5f ? mc_gipixel_water_light() : nil;
}
// The traced water mirror (mcopt.shade.ptgi.test.reflections), only beside the transported light above.
extern id<MTLTexture> mc_gipixel_water_reflection(void);
id<MTLTexture> mc_water_gi_reflection(void) {
	return mc_water_gi_light() ? mc_gipixel_water_reflection() : nil;
}
// The refracted view through water (mcopt.shade.ptgi.test.refraction) and the caustics variant (.caustics), likewise.
extern id<MTLTexture> mc_gipixel_water_refraction(void);
extern int mc_gipixel_water_caustics(void);
id<MTLTexture> mc_water_gi_refraction(void) {
	return mc_water_gi_light() ? mc_gipixel_water_refraction() : nil;
}
int mc_water_gi_caustics(void) {
	return mc_water_gi_light() && mc_gipixel_water_caustics();
}
// The still water above each column (mcopt.shade.ptgi.test.refraction) for the sun under water in every shaded terrain
// pass, with its world corner (xyz, w the side) for fragment buffer 25.
extern id<MTLTexture> mc_gipixel_water_columns(float *origin);
id<MTLTexture> mc_water_gi_columns(void) {
	return water ? mc_gipixel_water_columns(NULL) : nil;
}
// The traced glass mirror (mcopt.shade.ptgi.test.reflections.glass) for stained glass, with or without water in the scene.
extern id<MTLTexture> mc_gipixel_glass_reflection(void), mc_gipixel_glass_info(void);
extern id<MTLTexture> mc_gipixel_translucent_volume(void);
id<MTLTexture> mc_water_gi_glass(void) {
	return water && water->params.state[0] > 0.5f ? mc_gipixel_glass_reflection() : nil;
}

// Called with the shade globals, including on reopened encoders and when water is off. The hand and particle
// variants still declare a 3D texture during warm-up, on skipped resolves and after a live PTGI toggle.
void mc_water_bind_volume(id<MTLRenderCommandEncoder> r, id<MTLTexture> fallback) {
	id<MTLTexture> translucent = mc_gipixel_translucent_volume() ?: fallback;
	[r setFragmentTexture:translucent atIndex:38];
}

void mc_water_bind(Enc *enc) {
	id<MTLRenderCommandEncoder> r = enc->render;
	WaterState *s = water;
	if (!r || !s) return;
	int valid = s->params.state[0] > 0.5f;
	[r setFragmentTexture:valid ? s->color : s->dummyColor atIndex:18];
	id<MTLTexture> traced = mc_water_gi_light();
	if (traced) [r setFragmentTexture:traced atIndex:32];
	id<MTLTexture> mirror = mc_water_gi_reflection();
	// (texture 28: the coloured light volume binds its fine grid at fragment texture 33 after this, mc_cl_bind_render)
	if (mirror) [r setFragmentTexture:mirror atIndex:28];
	id<MTLTexture> bent = mc_water_gi_refraction();
	if (bent) [r setFragmentTexture:bent atIndex:36];
	float columnsOrigin[4];
	id<MTLTexture> columns = mc_gipixel_water_columns(columnsOrigin);
	if (columns) {
		[r setFragmentTexture:columns atIndex:37];
		[r setFragmentBytes:columnsOrigin length:sizeof(columnsOrigin) atIndex:25];
	}
	id<MTLTexture> glass = mc_water_gi_glass();
	if (glass) {
		[r setFragmentTexture:glass atIndex:34];
		[r setFragmentTexture:mc_gipixel_glass_info() atIndex:35];
	}
	[r setFragmentTexture:valid ? s->depth : s->dummyDepth atIndex:19];
	[r setFragmentTexture:s->params.state[3] > 0.5f ? s->waves : s->dummyColor atIndex:20];
	[r setFragmentTexture:s->params.state[3] > 0.5f ? (s->detailBaked && s->detail ? s->detail : s->waves) : s->dummyColor atIndex:22];
	[r setFragmentTexture:valid && s->pyr && s->pyrPso && s->pyr2Pso ? s->pyr : valid && s->hz && s->hzPso ? s->hz : s->dummyHz atIndex:21];
	if (s->pyrPso && s->hzPso) [r setFragmentTexture:valid && s->hz ? s->hz : s->dummyHz atIndex:31]; // (dev: both marches)
	// The wake is the optional final float4. Preserve the original binding size when the simulation is idle.
	BOOL wake = s->params.wake[0] > 0.0f;
	[r setFragmentBytes:&s->params length:(wake ? sizeof(WaterParams) : offsetof(WaterParams, wake)) atIndex:23];
	// (read only while far.z says this frame's was made)
	[r setFragmentBuffer:s->mirror ? s->mirror : s->dummyMirror offset:0 atIndex:21];
	if (wake) [r setFragmentTexture:s->wake ?: s->dummyColor atIndex:44]; // (WaterWake)
	if (s->params.rhist[3] > 0.0f) { // (2026-11-06) the reflection history's code is compiled in (SHADE_WATER_RHIST)
		int have = s->rh[0] && s->rh[1];
		[r setFragmentTexture:have ? s->rh[s->rhCur ^ 1] : s->dummyColor atIndex:29];
		[r setFragmentTexture:have ? s->rh[s->rhCur] : s->dummyRh atIndex:30];
	}
}

// The scene copy at the switch to translucent terrain: ends the open render encoder (stored), copies colour attachment 0
// and the depth attachment, reopens the pass (loaded back) and binds the copies. Returns 1 when it did (the caller must
// then restore the frontend state, the native reopen hook restores shade globals), 0 when there was nothing
// to copy (no open encoder, no depth or colour attachment, or a memoryless one), with the encoder untouched.
int mc_water_capture(Enc *enc, WaterState *s) {
	if (!enc->render || !enc->depth || enc->colorCount < 1 || !enc->colors[0]) return 0;
	id<MTLTexture> color = enc->colors[0], depth = enc->depth;
	if (color.storageMode == MTLStorageModeMemoryless || depth.storageMode == MTLStorageModeMemoryless || color.sampleCount != 1 || depth.sampleCount != 1) return 0;
	@autoreleasepool {
		s->color = copyTarget(enc->ctx, s->color, color, @"mcopt shade water: scene copy");
		s->depth = copyTarget(enc->ctx, s->depth, depth, @"mcopt shade water: depth copy");
		if (!s->color || !s->depth) return 0;
		id<MTLCommandBuffer> cb = mc_frame_cmd(enc);  // ends the render encoder: every live attachment is stored
		// only the pass's viewport: under TAAU dynamic resolution the world draws into a sub-rect of fixed-size targets
		// (the shaders map NDC to that sub-rect, SHADE_WATER_SUBRECT), so the rest is stale and never read
		NSUInteger cw = enc->width > 0 ? MIN((NSUInteger) enc->width, MIN(color.width, depth.width)) : MIN(color.width, depth.width);
		NSUInteger ch = enc->height > 0 ? MIN((NSUInteger) enc->height, MIN(color.height, depth.height)) : MIN(color.height, depth.height);
		bool whole = cw == color.width && ch == color.height && cw == depth.width && ch == depth.height;
		// (2.0.1 opt) Encode the color + depth blit copy FIRST (depends only on the ended world pass), BEFORE the depth pyramid!
		// Previously the 72 MB scene copy shared one blit encoder with the tiny pyrFar copy, forcing it to stall behind all 3
		// pyramid passes instead of overlapping with pyramid generation on the GPU.
		{
			id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
			b.label = @"mcopt shade water: scene copy";
			if (whole) {
				[b copyFromTexture:color toTexture:s->color];
				[b copyFromTexture:depth toTexture:s->depth];
			} else {
				[b copyFromTexture:color sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(cw, ch, 1)
					toTexture:s->color destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
				[b copyFromTexture:depth sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(cw, ch, 1)
					toTexture:s->depth destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
			}
			[b endEncoding];
		}
		NSUInteger pyrFarW = 0, pyrFarH = 0, pyrFarY = 0; // (the 128-pixel blocks made this frame: copied into the pyramid below)
		int marches = s->params.tune[1] > 0.0f && s->params.tune[2] > 0.0f && !(s->dev & 1);
		if (s->pyrPso && s->pyr2Pso && marches) {
			NSUInteger ew = (depth.width + 7) / 8, eh = (depth.height + 7) / 8;
			NSUInteger bw = (depth.width + 15) / 16, bh = (depth.height + 15) / 16;
			NSUInteger tw = (depth.width + 127) / 128, th = (depth.height + 127) / 128;
			if (!s->pyr || s->pyr.width != bw || s->pyr.height != bh + th) {
				[s->pyr release];
				[s->pyrTop release];
				[s->pyrFar release];
				MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG16Float width:bw height:bh + th mipmapped:NO];
				td.storageMode = MTLStorageModePrivate;
				td.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
				s->pyr = [enc->ctx->device newTextureWithDescriptor:td];
				s->pyr.label = @"mcopt shade water: depth pyramid";
				td.width = ew;
				td.height = eh;
				s->pyrTop = [enc->ctx->device newTextureWithDescriptor:td];
				s->pyrTop.label = @"mcopt shade water: depth pyramid, 8-pixel blocks";
				td.width = tw;
				td.height = th;
				s->pyrFar = [enc->ctx->device newTextureWithDescriptor:td];
				s->pyrFar.label = @"mcopt shade water: depth pyramid, 128-pixel blocks";
			}
			NSUInteger vw = (cw + 7) / 8, vh = (ch + 7) / 8;     // the 8-pixel blocks of the rendered rect
			NSUInteger mw = (cw + 15) / 16, mh = (ch + 15) / 16; // the 16-pixel ones
			pyrFarW = (cw + 127) / 128;
			pyrFarH = (ch + 127) / 128;
			pyrFarY = bh;
			for (int level = 0; level < 3; level++) {
				MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
				id<MTLTexture> dst = level == 0 ? s->pyrTop : level == 1 ? s->pyr : s->pyrFar;
				NSUInteger w = level == 0 ? vw : level == 1 ? mw : pyrFarW, h = level == 0 ? vh : level == 1 ? mh : pyrFarH;
				rp.colorAttachments[0].texture = dst;
				rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
				rp.colorAttachments[0].storeAction = MTLStoreActionStore;
				// (2.0.1 opt) clip TBDR renderTarget grid to the live TAAU sub-rect
				if (w < dst.width || h < dst.height) {
					rp.renderTargetWidth = MIN(w, dst.width);
					rp.renderTargetHeight = MIN(h, dst.height);
				}
				id<MTLRenderCommandEncoder> r = [cb renderCommandEncoderWithDescriptor:rp];
				r.label = level == 0 ? @"mcopt shade water: depth pyramid 8" : level == 1 ? @"mcopt shade water: depth pyramid 16" : @"mcopt shade water: depth pyramid 128";
				[r setRenderPipelineState:level ? s->pyr2Pso : s->pyrPso];
				[r setFragmentTexture:level == 0 ? depth : level == 1 ? s->pyrTop : s->pyr atIndex:0];
				int32_t u[8] = {level == 2 ? 8 : 2, 0, 0, level == 2 ? 4 : 1, (int32_t) (level == 0 ? cw : level == 1 ? vw : mw), (int32_t) (level == 0 ? ch : level == 1 ? vh : mh), 0, 0};
				[r setViewport:(MTLViewport) {0, 0, (double) w, (double) h, 0, 1}];
				[r setScissorRect:(MTLScissorRect) {0, 0, w, h}];
				[r setFragmentBytes:u length:sizeof(u) atIndex:0];
				[r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
				[r endEncoding];
			}
			if (pyrFarW > 0 && s->pyrFar && s->pyr) {
				id<MTLBlitCommandEncoder> pb = [cb blitCommandEncoder];
				pb.label = @"mcopt shade water: pyr128 copy";
				[pb copyFromTexture:s->pyrFar sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(pyrFarW, pyrFarH, 1)
					toTexture:s->pyr destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, pyrFarY, 0)];
				[pb endEncoding];
			}
		}
		if (s->hzPso) { // (alone, or beside the pyramid for the in-session pricing of the two marches: mcopt.shade.water.ssrBoth)
			NSUInteger hw = (depth.width + 1) / 2, hh = (depth.height + 1) / 2;
			if (!s->hz || s->hz.width != hw || s->hz.height != hh) {
				[s->hz release];
				MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float width:hw height:hh mipmapped:NO];
				td.storageMode = MTLStorageModePrivate;
				td.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
				s->hz = [enc->ctx->device newTextureWithDescriptor:td];
				s->hz.label = @"mcopt shade water: coarse depth";
			}
			NSUInteger lhw = (cw + 1) / 2, lhh = (ch + 1) / 2;
			MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
			rp.colorAttachments[0].texture = s->hz;
			rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
			rp.colorAttachments[0].storeAction = MTLStoreActionStore;
			if (!whole) {
				rp.renderTargetWidth = MIN(lhw, s->hz.width);
				rp.renderTargetHeight = MIN(lhh, s->hz.height);
			}
			id<MTLRenderCommandEncoder> r = [cb renderCommandEncoderWithDescriptor:rp];
			r.label = @"mcopt shade water: coarse depth";
			if (!whole) [r setViewport:(MTLViewport) {0, 0, (double) lhw, (double) lhh, 0, 1}];
			[r setRenderPipelineState:s->hzPso];
			[r setFragmentTexture:depth atIndex:0];
			[r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
			[r endEncoding];
		}
		// (2026-11-06) the reflection history: its pair at the attachment's size (the water writes at its fragment's pixel), cleared
		// when new (tag 0: no texel of it passes for last frame's)
		if (s->params.rhist[0] > 0.0f && s->params.rhist[3] > 0.0f) {
			if (rhistTargets(enc->ctx, s, color.width, color.height)) {
				s->params.rhist[1] = 0.0f;
				for (int i = 0; i < 2; i++) {
					if (!s->rh[i]) continue;
					MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
					rp.colorAttachments[0].texture = s->rh[i];
					rp.colorAttachments[0].loadAction = MTLLoadActionClear;
					rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
					rp.colorAttachments[0].storeAction = MTLStoreActionStore;
					id<MTLRenderCommandEncoder> c = [cb renderCommandEncoderWithDescriptor:rp];
					c.label = @"mcopt shade water: reflection history clear";
					[c endEncoding];
				}
			}
			if (!s->rh[0] || !s->rh[1]) s->params.rhist[1] = 0.0f;
			s->rhCaptured = s->rh[0] && s->rh[1];
		}
		// (dev) MCOPT_WATER_DUMP=<path prefix> [MCOPT_WATER_DUMP_AT=<capture number, 600>]: that capture's depth (rendered rect, raw
		// float32 rows) and ShadeFrame to <prefix>.depth / .frame / .size, for replaying the SSR march outside the game
		{
			static int dumpAt = -1;
			static const char *dumpPath;
			if (dumpAt < 0) {
				dumpPath = getenv("MCOPT_WATER_DUMP");
				const char *at = getenv("MCOPT_WATER_DUMP_AT");
				dumpAt = dumpPath ? (at ? atoi(at) : 600) : 0;
			}
			const void *fb = mc_shade_frame_bytes();
			if (dumpAt > 0 && s->captures + 1 == dumpAt && fb) {
				id<MTLBuffer> out = [enc->ctx->device newBufferWithLength:cw * ch * 4 options:MTLResourceStorageModeShared];
				id<MTLBlitCommandEncoder> db = [cb blitCommandEncoder];
				[db copyFromTexture:depth sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(cw, ch, 1)
					toBuffer:out destinationOffset:0 destinationBytesPerRow:cw * 4 destinationBytesPerImage:cw * ch * 4];
				[db endEncoding];
				id<MTLBuffer> pout = nil;
				NSUInteger pw = s->pyr ? s->pyr.width : 0, ph = s->pyr ? s->pyr.height : 0;
				if (s->pyr && s->pyrPso && s->pyr2Pso) { // the pyramid as the GPU made it (.pyr: RG16F rows, .pyrsize)
					pout = [enc->ctx->device newBufferWithLength:pw * ph * 4 options:MTLResourceStorageModeShared];
					id<MTLBlitCommandEncoder> pbl = [cb blitCommandEncoder];
					[pbl copyFromTexture:s->pyr sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(pw, ph, 1)
						toBuffer:pout destinationOffset:0 destinationBytesPerRow:pw * 4 destinationBytesPerImage:pw * ph * 4];
					[pbl endEncoding];
				}
				NSData *frame = [NSData dataWithBytes:fb length:1024];
				NSString *prefix = [NSString stringWithUTF8String:dumpPath];
				NSUInteger w = cw, h = ch;
				[cb addCompletedHandler:^(id<MTLCommandBuffer> done) {
					[[NSData dataWithBytes:out.contents length:w * h * 4] writeToFile:[prefix stringByAppendingString:@".depth"] atomically:YES];
					[frame writeToFile:[prefix stringByAppendingString:@".frame"] atomically:YES];
					[[[NSString stringWithFormat:@"%lu %lu\n", (unsigned long) w, (unsigned long) h] dataUsingEncoding:NSUTF8StringEncoding]
						writeToFile:[prefix stringByAppendingString:@".size"] atomically:YES];
					if (pout) {
						[[NSData dataWithBytes:pout.contents length:pw * ph * 4] writeToFile:[prefix stringByAppendingString:@".pyr"] atomically:YES];
						[[[NSString stringWithFormat:@"%lu %lu\n", (unsigned long) pw, (unsigned long) ph] dataUsingEncoding:NSUTF8StringEncoding]
							writeToFile:[prefix stringByAppendingString:@".pyrsize"] atomically:YES];
						[pout release];
					}
					[out release];
				}];
			}
		}
		// (2026-12-25, mcopt.shade.water.mirror) the mirrored scene's depth map, from the depth copy: cleared, every pixel under the
		// surface's plane projected to its image's place, one-pixel holes closed
		if (s->mirrorWant > 0 && s->mirrorPso && s->mirrorClosePso && mc_shade_frame_bytes() && s->params.state[1] > 0.0f && s->params.tune[1] > 0.0f) {
			// (water.metal's layout: the images, their nearest per 8 x 8 and per 128 x 128, the picture's three edges)
			NSUInteger longest = MAX(depth.width, depth.height);
			NSUInteger words = depth.width * depth.height + ((depth.width + 7) / 8) * ((depth.height + 7) / 8) + ((depth.width + 127) / 128) * ((depth.height + 127) / 128)
				+ 3 * (2 * ((longest + 15) / 16) + (longest + 127) / 128);
			if (!s->mirror || s->mirror.length != words * 4) {
				[s->mirror release];
				s->mirror = [enc->ctx->device newBufferWithLength:words * 4 options:MTLResourceStorageModePrivate];
				s->mirror.label = @"mcopt shade water: mirror map";
			}
			if (s->mirror) {
				id<MTLBlitCommandEncoder> mb = [cb blitCommandEncoder];
				mb.label = @"mcopt shade water: mirror map clear";
				[mb fillBuffer:s->mirror range:NSMakeRange(0, words * 4) value:0xff];
				[mb endEncoding];
				id<MTLComputeCommandEncoder> mc = [cb computeCommandEncoder];
				mc.label = @"mcopt shade water: mirror map";
				float plane[4] = { s->params.state[1], fminf(s->params.tune[1], 28.0f), 0.0f, 0.0f };
				MTLSize groups = MTLSizeMake((cw + 15) / 16, (ch + 15) / 16, 1), group = MTLSizeMake(16, 16, 1);
				if (mc_shade_bind_compute(mc)) {
					[mc setComputePipelineState:s->mirrorPso];
					[mc setTexture:s->depth atIndex:0];
					[mc setBytes:plane length:sizeof plane atIndex:0];
					[mc setBuffer:s->mirror offset:0 atIndex:1];
					[mc dispatchThreadgroups:groups threadsPerThreadgroup:group];
					[mc setComputePipelineState:s->mirrorClosePso];
					[mc dispatchThreadgroups:groups threadsPerThreadgroup:group];
					s->params.far[2] = s->farZ + 4096.0f * s->mirrorWant;
				}
				[mc endEncoding];
			}
		}
		// reopenBind copies WaterParams by value. Publish validity before it binds the scene, depth and GI textures.
		s->params.state[0] = 1.0f;
		mc_reopen_why = "after water copy";
		mc_render_reopen(enc);
		if (!mc_reopen_hook) mc_water_bind(enc);
	}
	s->captures++;
	return 1;
}

// The coarse-depth pipeline (a ShadeRender pipeline handle: water.metal shade_water_hz_fs into R32Float); retained.
void mc_water_set_hz(WaterState *s, id<MTLRenderPipelineState> pso) {
	[pso retain];
	[s->hzPso release];
	s->hzPso = pso;
}

// (2026-12-25, mcopt.shade.water.mirror) the mirror map's kernels (ShadeRender compute pipeline handles: water.metal shade_water_mirror
// and shade_water_mirror_close); retained. Without them no map is made and the surface seen from below keeps its search.
void mc_water_set_mirror(WaterState *s, id<MTLComputePipelineState> pso, id<MTLComputePipelineState> close) {
	[pso retain];
	[close retain];
	[s->mirrorPso release];
	[s->mirrorClosePso release];
	s->mirrorPso = pso;
	s->mirrorClosePso = close;
}

// (candidate 8) the exact march's depth pyramid pipelines (water.metal shade_water_pyr_fs / _pyr2_fs into RG16Float); retained. With it set the
// capture makes the pyramid instead of the coarse depth.
void mc_water_set_pyr(WaterState *s, id<MTLRenderPipelineState> pso, id<MTLRenderPipelineState> pso2) {
	[pso retain];
	[pso2 retain];
	[s->pyrPso release];
	[s->pyr2Pso release];
	s->pyrPso = pso;
	s->pyr2Pso = pso2;
}

// The baked wave field's texture (size^2, made on first use): ShadeWater.bake renders mip 0 with a ShadeRender pass, then calls
// mc_water_waves_done. RenderTarget|ShaderRead, private, losslessly compressed.
static id<MTLTexture> wavesTexture(Ctx *ctx, int size, NSString *label) {
	if (size < 64) size = 64;
	@autoreleasepool {
		MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:size height:size mipmapped:YES];
		td.storageMode = MTLStorageModePrivate;
		td.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
		id<MTLTexture> t = [ctx->device newTextureWithDescriptor:td];
		t.label = label;
		return t;
	}
}

id<MTLTexture> mc_water_waves(Ctx *ctx, WaterState *s, int size) {
	if (!s->waves || s->waves.width != (NSUInteger)size) {
		id<MTLTexture> next = wavesTexture(ctx, size, @"mcopt shade water: baked waves");
		if (!next) return nil;
		[s->waves release];
		s->waves = next;
	}
	s->swellBaked = 0;
	return s->waves;
}

// M2.1: the fine-ripple layer's texture (same size and format), rendered right after the long waves' (ShadeWater.bake);
// mc_water_waves_done makes its mips too. Bound at texture(22) when it was rendered this frame.
id<MTLTexture> mc_water_waves_detail(Ctx *ctx, WaterState *s, int size) {
	if (!s->detail) s->detail = wavesTexture(ctx, size, @"mcopt shade water: baked ripples");
	s->detailBaked = 1;
	return s->detail;
}

// (2.0.1 opt) baked sea swell (RGBA16F 256^2, mipmapped), published as ShadeResources.waterSwell (15); far.w signals valid.
id<MTLTexture> mc_water_waves_swell(Ctx *ctx, WaterState *s, int size) {
	if (!s->swell) s->swell = wavesTexture(ctx, size, @"mcopt shade water: baked swell");
	s->swellBaked = 1;
	s->swellValid = 1;
	return s->swell;
}

// After the bake pass wrote mip 0: the mip chain (one blit), and the shaders may sample it this frame (state.w / far.w).
void mc_water_waves_done(Enc *enc, WaterState *s) {
	if (!s->waves) return;
	@autoreleasepool {
		id<MTLCommandBuffer> cb = mc_frame_cmd(enc);
		id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
		b.label = @"mcopt shade water: wave mips";
		[b generateMipmapsForTexture:s->waves];
		if (s->detailBaked && s->detail) [b generateMipmapsForTexture:s->detail];
		if (s->swellBaked && s->swell) [b generateMipmapsForTexture:s->swell];
		[b endEncoding];
	}
	s->params.state[3] = 1.0f;
	s->params.far[3] = (s->swellValid && s->swell) ? 1.0f : 0.0f;
}

// (1.2.9 pricing, -Dmcopt.shade.water.devNoBake) last bake's waves stay bound this frame, without a bake
void mc_water_waves_keep(WaterState *s) {
	if (s->waves) s->params.state[3] = 1.0f;
	if (s->swellValid && s->swell) s->params.far[3] = 1.0f;
}

id<MTLTexture> mc_water_scene_copy(WaterState *s) { return s->color; }
id<MTLTexture> mc_water_depth_copy(WaterState *s) { return s->depth; }

// (WaterWake) the player's wake sim's texture for this frame (RGBA16F, made and stepped by Java); retained, bound at texture(44).
void mc_water_set_wake(WaterState *s, id<MTLTexture> tex) {
	if (s->wake == tex) return;
	[tex retain];
	[s->wake release];
	s->wake = tex;
}
