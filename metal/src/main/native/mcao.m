// Copyright 2026 mcopt-shade contributors
//
// Licensed under the Apache License, Version 2.0 (the "License"); you may not use this file except in compliance with the
// License. You may obtain a copy of the License at http://www.apache.org/licenses/LICENSE-2.0. Unless required by applicable
// law or agreed to in writing, software distributed under the License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES
// OR CONDITIONS OF ANY KIND, either express or implied. See the License for the specific language governing permissions and
// limitations under the License.
//
// Ground-truth ambient occlusion (mcopt.metal.shade.ao, resources/mcopt/shade/ao.metal): the two passes' pipelines, their
// targets and the per-frame encoding, on the frame's command buffer (mc_frame_cmd ends whatever the backend had open) after
// the world is drawn:
//   ao_gtao (raw AO + view depth + contact shadow) -> ao_temporal (filtered, blended with last frame's, into the history ping-pong).
// Targets: private RenderTarget|ShaderRead RGBA16Float (compressible; AO, view depth, contact shadow) at the size the caller asks for (half the world target).
// The history written this frame is what the next frame's terrain reads (ShadeAo.frame sets ShadeResources.aoHist to it).
// Manual retain/release (the dylib builds with -fno-objc-arc).
#import "mcmetal.h"

int mc_shade_bind_render(id<MTLRenderCommandEncoder> r);

typedef struct {
	id<MTLLibrary> lib;
	id<MTLRenderPipelineState> gtao, temporal;
	id<MTLTexture> raw, hist[2];
	int width, height, cur;
} AoState;

static id<MTLRenderPipelineState> aoPso(id<MTLDevice> dev, id<MTLLibrary> lib, NSString *fragment, char *err, int errCap) {
	NSError *e = nil;
	id<MTLFunction> fs = [lib newFunctionWithName:fragment];
	id<MTLFunction> vs = [lib newFunctionWithName:@"ao_vs"];
	if (!fs || !vs) {
		snprintf(err, errCap, "%s: missing function", fragment.UTF8String);
		[fs release];
		[vs release];
		return nil;
	}
	MTLRenderPipelineDescriptor *pd = [[MTLRenderPipelineDescriptor new] autorelease];
	pd.label = fragment;
	pd.vertexFunction = [vs autorelease];
	pd.fragmentFunction = [fs autorelease];
	pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA16Float;
	id<MTLRenderPipelineState> p = [dev newRenderPipelineStateWithDescriptor:pd error:&e];
	if (!p) snprintf(err, errCap, "%s pipeline: %s", fragment.UTF8String, e.localizedDescription.UTF8String);
	return p;
}

// Compiles the passes (source = ShadeMsl.prelude + ao.metal). NULL with the message in err on failure.
AoState *mc_ao_new(Ctx *ctx, const char *source, char *err, int errCap) {
	@autoreleasepool {
		MTLCompileOptions *o = [[MTLCompileOptions new] autorelease];
		o.languageVersion = MTLLanguageVersion3_0;
		o.mathMode = mc_math();
		NSError *e = nil;
		id<MTLLibrary> lib = [ctx->device newLibraryWithSource:[NSString stringWithUTF8String:source] options:o error:&e];
		if (!lib) {
			snprintf(err, errCap, "%s", e.localizedDescription.UTF8String);
			return NULL;
		}
		AoState *s = calloc(1, sizeof(AoState));
		s->lib = lib;
		s->gtao = aoPso(ctx->device, lib, @"ao_gtao", err, errCap);
		s->temporal = s->gtao ? aoPso(ctx->device, lib, @"ao_temporal", err, errCap) : nil;
		if (!s->gtao || !s->temporal) {
			[s->gtao release];
			[s->temporal release];
			[lib release];
			free(s);
			return NULL;
		}
		return s;
	}
}

void mc_ao_free(AoState *s) {
	if (!s) return;
	[s->gtao release];
	[s->temporal release];
	[s->raw release];
	[s->hist[0] release];
	[s->hist[1] release];
	[s->lib release];
	free(s);
}

static id<MTLTexture> aoTarget(id<MTLDevice> dev, int w, int h, NSString *label) {
	MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:w height:h mipmapped:NO];
	td.storageMode = MTLStorageModePrivate;
	td.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
	id<MTLTexture> t = [dev newTextureWithDescriptor:td];
	t.label = label;
	return t;
}

static void aoPass(id<MTLCommandBuffer> cb, id<MTLTexture> out, id<MTLRenderPipelineState> p, NSString *label, const void *params,
	int paramBytes, id<MTLTexture> t0, id<MTLTexture> t1, id<MTLTexture> t2, int liveW, int liveH) {
	MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
	rp.colorAttachments[0].texture = out;
	rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
	rp.colorAttachments[0].storeAction = MTLStoreActionStore;
	// the live part only (TAAU dynamic resolution), as the render area and the viewport: the tiles past it cost nothing
	int sub = liveW > 0 && liveH > 0 && (liveW < (int) out.width || liveH < (int) out.height);
	if (sub) {
		rp.renderTargetWidth = (NSUInteger) MIN(liveW, (int) out.width);
		rp.renderTargetHeight = (NSUInteger) MIN(liveH, (int) out.height);
	}
	id<MTLRenderCommandEncoder> r = [cb renderCommandEncoderWithDescriptor:rp];
	r.label = label;
	[r setRenderPipelineState:p];
	if (sub) [r setViewport:(MTLViewport) {0, 0, MIN(liveW, (int) out.width), MIN(liveH, (int) out.height), 0, 1}];
	mc_shade_bind_render(r);
	[r setFragmentBytes:params length:paramBytes atIndex:0];
	if (t0) [r setFragmentTexture:t0 atIndex:0];
	if (t1) [r setFragmentTexture:t1 atIndex:1];
	if (t2) [r setFragmentTexture:t2 atIndex:2];
	[r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
	[r endEncoding];
}

// One frame of AO from depth (the main depth) into the next history target, width x height (the AO targets' size; they are
// remade when it changes, and the history is then invalid: AoParams.temporal.z must be 0 that frame). Returns the history
// texture written (an MTLTexture*, owned by the state: valid until the size changes or mc_ao_free), or 0.
uint64_t mc_ao_render(Enc *enc, AoState *s, id<MTLTexture> depth, const void *params, int paramBytes, int width, int height, int liveW,
	int liveH) {
	if (!enc || !s || !depth || width <= 0 || height <= 0) return 0;
	@autoreleasepool {
		id<MTLDevice> dev = enc->ctx->device;
		if (!s->raw || s->width != width || s->height != height) {
			[s->raw release];
			[s->hist[0] release];
			[s->hist[1] release];
			s->raw = aoTarget(dev, width, height, @"mcopt shade: AO raw");
			s->hist[0] = aoTarget(dev, width, height, @"mcopt shade: AO history 0");
			s->hist[1] = aoTarget(dev, width, height, @"mcopt shade: AO history 1");
			s->width = width;
			s->height = height;
			s->cur = 0;
		}
		if (!s->raw || !s->hist[0] || !s->hist[1]) return 0;
		id<MTLCommandBuffer> cb = mc_frame_cmd(enc);
		if (!cb) return 0;
		int prev = s->cur, next = 1 - s->cur;
		aoPass(cb, s->raw, s->gtao, @"mcopt shade: AO (GTAO)", params, paramBytes, depth, nil, nil, liveW, liveH);
		aoPass(cb, s->hist[next], s->temporal, @"mcopt shade: AO temporal", params, paramBytes, s->raw, s->hist[prev], depth, liveW, liveH);
		s->cur = next;
		return (uint64_t) s->hist[next];
	}
}
