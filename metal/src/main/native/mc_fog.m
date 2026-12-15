// Copyright 2026 mcopt-shade contributors
//
// Licensed under the Apache License, Version 2.0 (the "License"); you may not use this file except in compliance with the
// License. You may obtain a copy of the License at http://www.apache.org/licenses/LICENSE-2.0. Unless required by applicable
// law or agreed to in writing, software distributed under the License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES
// OR CONDITIONS OF ANY KIND, either express or implied. See the License for the specific language governing permissions and
// limitations under the License.
//
// Cloudlike fog (mcopt.metal.shade.fog, resources/mcopt/shade/fog.metal): the passes' pipelines, their targets and the
// per-frame encoding. Mirrors mcvl.m's shape:
//   march (fog res) -> temporal (fog res, history ping-pong) -> composite (full res, onto the HDR world target in place)
//
// Deliberately smaller than the VL module: no canopy pass, no shade grid, no veil, no radial blur. The fog's medium is a
// noise field lit by a short march toward the sun, so it needs one march and one history and nothing else.
//
// Fog-resolution targets are private RenderTarget|ShaderRead RGBA16Float. The march is lossless (its alpha is an exact
// transmittance that the temporal pass feeds back); nothing here is compressed.
//
// The density noise is the clouds module's own 3D texture, handed in by the caller (mc_fog_render's `noise`): fog and cloud
// density must be the same field, so the fog band and the cloud above it share their shapes.
//
// Manual retain/release (the dylib builds with -fno-objc-arc).
#import "mcmetal.h"

int mc_shade_bind_render(id<MTLRenderCommandEncoder> r);

typedef struct {
	id<MTLLibrary> lib;
	id<MTLRenderPipelineState> march, temporal, composite;
	MTLPixelFormat compositeFormat;
	id<MTLTexture> raw, hist[2];
	int width, height, cur;
} FogState;

void mc_fog_free(FogState *s);

static id<MTLRenderPipelineState> fogPso(id<MTLDevice> dev, id<MTLLibrary> lib, NSString *fragment, MTLPixelFormat c0,
	MTLPixelFormat c1, char *err, int errCap) {
	NSError *e = nil;
	MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
	d.label = fragment;
	id<MTLFunction> vf = [lib newFunctionWithName:@"fog_vs"];
	id<MTLFunction> ff = [lib newFunctionWithName:fragment];
	d.vertexFunction = vf;
	d.fragmentFunction = ff;
	d.colorAttachments[0].pixelFormat = c0;
	if (c1 != MTLPixelFormatInvalid) d.colorAttachments[1].pixelFormat = c1;
	id<MTLRenderPipelineState> p = [dev newRenderPipelineStateWithDescriptor:d error:&e];
	[d release];
	[vf release];
	[ff release];
	if (!p) snprintf(err, errCap, "fog %s: %s", fragment.UTF8String, e ? e.localizedDescription.UTF8String : "?");
	return p;
}

static id<MTLTexture> fogTarget(id<MTLDevice> dev, MTLPixelFormat format, int w, int h, NSString *label) {
	MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:(NSUInteger) w height:(NSUInteger) h mipmapped:NO];
	td.storageMode = MTLStorageModePrivate;
	td.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
	id<MTLTexture> t = [dev newTextureWithDescriptor:td];
	t.label = label;
	return t;
}

// One render pass on cb: a full-screen triangle into out (plus out1 when given), t0..t2 the fragment textures.
//
// liveW x liveH: the part of the target this frame covers (TAAU dynamic resolution leaves the targets allocated for the
// largest scale), set as the render area and the viewport so the tiles past it are neither loaded nor stored.
static void fogPass(id<MTLCommandBuffer> cb, id<MTLTexture> out, id<MTLTexture> out1, id<MTLRenderPipelineState> p, NSString *label,
	const void *params, int paramBytes, id<MTLTexture> t0, id<MTLTexture> t1, id<MTLTexture> t2, int liveW, int liveH) {
	MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
	rp.colorAttachments[0].texture = out;
	rp.colorAttachments[0].loadAction = MTLLoadActionDontCare; // every texel of the live area is written
	rp.colorAttachments[0].storeAction = MTLStoreActionStore;
	if (out1) {
		rp.colorAttachments[1].texture = out1;
		rp.colorAttachments[1].loadAction = MTLLoadActionDontCare;
		rp.colorAttachments[1].storeAction = MTLStoreActionStore;
	}
	int w = liveW > 0 ? MIN(liveW, (int) out.width) : (int) out.width;
	int h = liveH > 0 ? MIN(liveH, (int) out.height) : (int) out.height;
	if (w < (int) out.width || h < (int) out.height) {
		rp.renderTargetWidth = (NSUInteger) w;
		rp.renderTargetHeight = (NSUInteger) h;
	}
	id<MTLRenderCommandEncoder> r = [cb renderCommandEncoderWithDescriptor:rp];
	r.label = label;
	[r setRenderPipelineState:p];
	[r setViewport:(MTLViewport) {0, 0, w, h, 0, 1}];
	mc_shade_bind_render(r);
	[r setFragmentBytes:params length:paramBytes atIndex:0];
	if (t0) [r setFragmentTexture:t0 atIndex:0];
	if (t1) [r setFragmentTexture:t1 atIndex:1];
	if (t2) [r setFragmentTexture:t2 atIndex:2];
	[r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
	[r endEncoding];
}

// Compiles the passes. NULL with the message in err on failure.
FogState *mc_fog_new(Ctx *ctx, const char *source, char *err, int errCap) {
	@autoreleasepool {
		FogState *s = calloc(1, sizeof(FogState));
		id<MTLDevice> dev = ctx->device;
		MTLCompileOptions *o = [[MTLCompileOptions new] autorelease];
		o.languageVersion = MTLLanguageVersion3_0;
		o.mathMode = mc_math();
		NSError *e = nil;
		s->lib = [dev newLibraryWithSource:[NSString stringWithUTF8String:source] options:o error:&e];
		if (!s->lib) {
			snprintf(err, errCap, "fog: %s", e ? e.localizedDescription.UTF8String : "?");
			mc_fog_free(s);
			return NULL;
		}
		s->march = fogPso(dev, s->lib, @"fog_march", MTLPixelFormatRGBA16Float, MTLPixelFormatInvalid, err, errCap);
		s->temporal = fogPso(dev, s->lib, @"fog_temporal", MTLPixelFormatRGBA16Float, MTLPixelFormatInvalid, err, errCap);
		// the composite writes the HDR world target in place: its format is decided by the first frame that runs it
		s->composite = nil;
		s->compositeFormat = MTLPixelFormatInvalid;
		if (!s->march || !s->temporal) {
			mc_fog_free(s);
			return NULL;
		}
		s->width = s->height = 0;
		return s;
	}
}

void mc_fog_free(FogState *s) {
	if (!s) return;
	@autoreleasepool {
		[s->march release];
		[s->temporal release];
		[s->composite release];
		[s->raw release];
		[s->hist[0] release];
		[s->hist[1] release];
		[s->lib release];
		free(s);
	}
}

// One frame of fog onto color (the HDR world target, read and written in place) from depth (its depth), with noise (the
// clouds' 3D texture) as the density field. params: FogParams (fog.metal), paramBytes of it. fogWidth x fogHeight: the march
// resolution; liveW x liveH the part of it this frame covers (0 = all of it). flags: 1 drop the history.
// Returns 0, or -1 when a pipeline cannot be built for the target's format (err).
int mc_fog_render(Enc *enc, FogState *s, id<MTLTexture> color, id<MTLTexture> depth, id<MTLTexture> noise, id<MTLTexture> weather,
	const void *params, int paramBytes, int fogWidth, int fogHeight, int liveW, int liveH, int flags, char *err, int errCap) {
	@autoreleasepool {
		if (!s || !color || !depth || !noise || !weather || fogWidth <= 0 || fogHeight <= 0) return -1;
		id<MTLDevice> dev = enc->ctx->device;
		if (!s->composite || s->compositeFormat != color.pixelFormat) {
			[s->composite release];
			s->composite = fogPso(dev, s->lib, @"fog_composite", color.pixelFormat, MTLPixelFormatInvalid, err, errCap);
			s->compositeFormat = color.pixelFormat;
			if (!s->composite) return -1;
		}
		int reset = (flags & 1) != 0;
		if (!s->raw || s->width != fogWidth || s->height != fogHeight) {
			[s->raw release];
			[s->hist[0] release];
			[s->hist[1] release];
			s->raw = fogTarget(dev, MTLPixelFormatRGBA16Float, fogWidth, fogHeight, @"mcopt shade: fog march");
			s->hist[0] = fogTarget(dev, MTLPixelFormatRGBA16Float, fogWidth, fogHeight, @"mcopt shade: fog history A");
			s->hist[1] = fogTarget(dev, MTLPixelFormatRGBA16Float, fogWidth, fogHeight, @"mcopt shade: fog history B");
			s->width = fogWidth;
			s->height = fogHeight;
			s->cur = 0;
			reset = 1;
		}
		// FogParams.temporal.y (float 37, the 8th float4's y): the temporal pass ignores the history this frame
		float local[48]; // FogParams: 176 bytes (11 x float4); room to spare
		if (paramBytes > (int) sizeof(local)) paramBytes = sizeof(local);
		memcpy(local, params, paramBytes);
		if (paramBytes >= 38 * 4) local[37] = reset ? 1.0f : local[37];
		params = local;
		id<MTLCommandBuffer> cb = mc_frame_cmd(enc);
		int next = 1 - s->cur;
		// When history is ignored (reset or temporal.x <= 0), fog_temporal is a pure copy of raw: render march directly into hist[next].
		int skipTemporal = reset || (paramBytes >= 38 * 4 && (local[37] > 0.5f || local[36] <= 0.0f));
		if (skipTemporal) {
			fogPass(cb, s->hist[next], nil, s->march, @"mcopt shade: fog march", params, paramBytes, depth, weather, noise, liveW, liveH);
		} else {
			fogPass(cb, s->raw, nil, s->march, @"mcopt shade: fog march", params, paramBytes, depth, weather, noise, liveW, liveH);
			fogPass(cb, s->hist[next], nil, s->temporal, @"mcopt shade: fog temporal", params, paramBytes, s->raw, s->hist[s->cur], depth, liveW, liveH);
		}
		s->cur = next;
		// the composite runs at the live resolution: load the scene, write it back fogged (under DRS avoid touching padding)
		int cw = liveW > 0 ? MIN(liveW, (int) color.width) : (int) color.width;
		int ch = liveH > 0 ? MIN(liveH, (int) color.height) : (int) color.height;
		MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
		rp.colorAttachments[0].texture = color;
		rp.colorAttachments[0].loadAction = MTLLoadActionLoad;
		rp.colorAttachments[0].storeAction = MTLStoreActionStore;
		if (cw < (int) color.width || ch < (int) color.height) {
			rp.renderTargetWidth = (NSUInteger) cw;
			rp.renderTargetHeight = (NSUInteger) ch;
		}
		id<MTLRenderCommandEncoder> r = [cb renderCommandEncoderWithDescriptor:rp];
		r.label = @"mcopt shade: fog composite";
		[r setRenderPipelineState:s->composite];
		[r setViewport:(MTLViewport) {0, 0, cw, ch, 0, 1}];
		mc_shade_bind_render(r);
		[r setFragmentBytes:params length:paramBytes atIndex:0];
		[r setFragmentTexture:s->hist[s->cur] atIndex:0];
		[r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
		[r endEncoding];
		return 0;
	}
}

// The blue motes are found by the fog's own march now (fog.metal fogMoteGlow), so the final pass no longer reads the fog's
// parameters: the head of FogParams is not copied out and nothing is bound at fragment buffer 25 any more.
