// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// MetalFX generates one intermediate display image for two consecutive path-traced game renders.
#import "mcmetal.h"
#import <CoreVideo/CoreVideo.h>
#if __has_include(<MetalFX/MTLFXFrameInterpolator.h>)
#import <MetalFX/MetalFX.h>
#define FG_HAS_METALFX 1
#else
#define FG_HAS_METALFX 0
#endif
#import <QuartzCore/CAMetalLayer.h>
#import <QuartzCore/CABase.h>
#include <mach/mach_time.h>
#include <simd/simd.h>
#include <os/lock.h>
#include <pthread.h>
#include <stdatomic.h>
#include <math.h>

int mc_xdr_on(void);
int mc_xdr_snapshot(id<MTLCommandBuffer>, id<MTLTexture>, id<MTLTexture>);
int mc_xdr_compose(id<MTLCommandBuffer>, id<MTLTexture>, id<MTLTexture>, int flip);
uint32_t mc_layer_display(CAMetalLayer *layer);

static NSString *fgSource =
	@
	"#include <metal_stdlib>\n"
	 "using namespace metal;\n"
	 "struct Reproject { float4x4 prevFromCurrent; float2 size; float2 live; };\n"
	 "struct ObjectMotion { float4x4 inverse, previous; uint4 info; float4 bounds[96]; };\n"
	 "static float2 fgVelocity(float4 previous, float2 uv, float d) {\n"
	 "    return previous.w>0 && d<.43 ? previous.xy/previous.w*.5+.5-uv : float2(0);\n"
	 "}\n"
	 "kernel void fg_motion(texture2d<float,access::read> src [[texture(0)]], texture2d<float,access::write> depth [[texture(1)]],\n"
	 "                      texture2d<half,access::write> motion [[texture(2)]], constant Reproject &r [[buffer(0)]],\n"
	 "                      uint2 id [[thread_position_in_grid]]) {\n"
	 "    if(any(id>=uint2(r.size))) return;\n"
	 "    float2 uv=(float2(id)+.5)/r.size;\n"
	 "    float d=src.read(min(uint2(uv*r.live),uint2(r.live)-1)).r;\n"
	 "    float4 previous=r.prevFromCurrent*float4(uv*2-1,d,1);\n"
	 "    depth.write(float4(d),id); motion.write(half4(half2(fgVelocity(previous,uv,d)),0,0),id);\n"
	 "}\n"
	 "kernel void fg_motion_objects(texture2d<float,access::read> src [[texture(0)]], texture2d<float,access::write> depth [[texture(1)]],\n"
	 "                              texture2d<half,access::write> motion [[texture(2)]], texture2d<half,access::read> material [[texture(3)]],\n"
	 "                              texture2d<float,access::read> rasterDepth [[texture(4)]], constant Reproject &r [[buffer(0)]],\n"
	 "                              constant ObjectMotion &objects [[buffer(1)]], uint2 id [[thread_position_in_grid]]) {\n"
	 "    if(any(id>=uint2(r.size))) return;\n"
	 "    float2 uv=(float2(id)+.5)/r.size;\n"
	 "    uint2 sample=min(uint2(uv*r.live),uint2(r.live)-1);\n"
	 "    float d=src.read(sample).r;\n"
	 "    float4 clip=float4(uv*2-1,d,1), previous=r.prevFromCurrent*clip;\n"
	 "    // The raster material's negative half range exclusively identifies actual entity fragments.\n"
	 "    uint tag=as_type<ushort>(material.read(sample).a);\n"
	 "    if (tag>=0x8400u && tag<=0xc3ffu && d>0 && abs(rasterDepth.read(sample).r-d)<1e-7) {\n"
	 "        float4 h=objects.inverse*clip;\n"
	 "        float3 pos=h.xyz/h.w;\n"
	 "        float3 translate=0; bool matched=false;\n"
	 "        for(uint i=0; i<min(32u,objects.info.x); i++) {\n"
	 "            if (all(pos>=objects.bounds[3*i].xyz) && all(pos<=objects.bounds[3*i+1].xyz)) {\n"
	 "                float3 delta=objects.bounds[3*i+2].xyz;\n"
	 "                if (matched && any(abs(delta-translate)>1e-5)) { translate=0; break; }\n"
	 "                translate=delta; matched=true;\n"
	 "            }\n"
	 "        }\n"
	 "        previous-=h.w*(objects.previous*float4(translate,0));\n"
	 "    }\n"
	 "    depth.write(float4(d),id); motion.write(half4(half2(fgVelocity(previous,uv,d)),0,0),id);\n"
	 "}\n"
	 // The level image, and (shaders off) the camera-locked hand: after the game's hand pass the main depth holds only
	 // the hand's depth, where the level's motion and depth are replaced (it moves with the camera).
	 "kernel void fg_capture(texture2d<float, access::read> color [[texture(0)]], texture2d<float, access::write> "
	 "level [[texture(1)]],\n"
	 "                       texture2d<float, access::read> hand [[texture(2)]], texture2d<float, access::write> depth "
	 "[[texture(3)]],\n"
	 "                       texture2d<half, access::write> motion [[texture(4)]], constant uint4 &a [[buffer(0)]], "
	 "uint2 id [[thread_position_in_grid]]) {\n"
	 "  if (id.x >= a.x || id.y >= a.y) return;\n"
	 "  if(a.w==0) level.write(color.read(id), id);\n"
	 "  if (a.z != 0) {\n"
	 "    float h = hand.read(id).r;\n"
	 "    if (h > 0.0) { depth.write(float4(h), id); motion.write(half4(0.0h), id); }\n"
	 "  }\n"
	 "}\n"
	 "struct V { float4 pos [[position]]; float2 uv; };\n"
	 "vertex V fg_vs(uint id [[vertex_id]]) {\n"
	 "  float2 p = float2((id << 1) & 2, id & 2);\n"
	 "  V v; v.pos = float4(p * 2.0 - 1.0, 0.0, 1.0); v.uv = p; return v;\n"
	 "}\n"
	 // The generated level image with the GUI on top. The GUI was drawn twice more, over black and over white: per
	 // channel it maps a background b to b * (white - black) + black, whatever its blend modes (over, multiply, invert,
	 // add).
	 "fragment float4 fg_composite(V v [[stage_in]], texture2d<float> g [[texture(0)]], texture2d<float> black "
	 "[[texture(1)]],\n"
	 "                             texture2d<float> white [[texture(2)]], sampler s [[sampler(0)]]) {\n"
	 "  float3 b = black.sample(s, v.uv).rgb;\n"
	 "  return float4(g.sample(s, v.uv).rgb * (white.sample(s, v.uv).rgb - b) + b, 1.0);\n"
	 "}\n"
	 // The actual composite supplies this frame's exact linear P3 HUD, including its SDR white level.
	 // Apply the camera's temporally interpolated world difference behind the newest HUD coverage.
	 "fragment half4 fg_hdr_gui(V v [[stage_in]], texture2d<half> g [[texture(0)]], texture2d<half> black "
	 "[[texture(1)]],\n"
	 "  texture2d<half> white [[texture(2)]],texture2d<half> world [[texture(3)]],texture2d<half> real [[texture(4)]]) "
	 "{\n"
	 "  uint2 dst=uint2(v.pos.xy), src=uint2(dst.x,g.get_height()-1-dst.y);\n"
	 "  half3 gain=white.read(src).rgb-black.read(src).rgb;\n"
	 "  return half4(max(half3(0), real.read(dst).rgb+gain*(g.read(src).rgb-world.read(src).rgb)),1);\n"
	 "}\n"
	 // Ring image -> drawable: both top-down, no flip.
	 "vertex V fg_copy_vs(uint id [[vertex_id]]) {\n"
	 "  float2 p = float2((id << 1) & 2, id & 2);\n"
	 "  V v; v.pos = float4(p * 2.0 - 1.0, 0.0, 1.0); v.uv = float2(p.x, 1.0 - p.y); return v;\n"
	 "}\n"
	 "fragment float4 fg_plain(V v [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]]) { return "
	 "t.sample(s, v.uv); }\n";

#define FG_RING 6
#define FG_LOG 1024

typedef struct {
	double target, shown, handler, start, done;
	int kind;
} FgPresent;
typedef struct {
	_Atomic unsigned references;
	os_unfair_lock lock;
	pthread_mutex_t scheduleMutex;
	pthread_cond_t scheduleCond;
	id<MTLComputePipelineState> motionPipeline, objectMotionPipeline, capture;
	id<MTLRenderPipelineState> composite, plain, copy, hdrGui;
	MTLPixelFormat displayFormat;
	id<MTLSamplerState> sampler;
	id<MTLCommandQueue> presentQueue;
	dispatch_queue_t worker;
	id interpolator;
	id<MTLTexture> color[2], depth, motion, out;
	int width, height, current;
	id<MTLTexture> images[FG_RING];
	BOOL busy[FG_RING];
	CAMetalLayer *layer;
	_Atomic uint64_t generation;
	CVDisplayLinkRef displayLink;
	CGDirectDisplayID display;
	_Atomic double period, anchor;
	double lastShown, scheduledFirst, work;
	long nextFrame, scheduledFrame;
	FgPresent log[FG_LOG];
	long head, rendered, realShown, generatedShown, dropped;
} Fg;

static Fg *retainFg(Fg *fg) {
	atomic_fetch_add(&fg->references, 1);
	return fg;
}
static void freeTextures(Fg *fg) {
	[fg->interpolator release];
	for (int i = 0; i < 2; i++)
		[fg->color[i] release];
	[fg->depth release];
	[fg->motion release];
	[fg->out release];
	fg->interpolator = nil;
	fg->color[0] = fg->color[1] = fg->depth = fg->motion = fg->out = nil;
	fg->width = fg->height = 0;
}

static void releaseFg(Fg *fg) {
	if (atomic_fetch_sub(&fg->references, 1) != 1)
		return;
	freeTextures(fg);
	for (int i = 0; i < FG_RING; i++)
		[fg->images[i] release];
	[fg->motionPipeline release];
	[fg->objectMotionPipeline release];
	[fg->capture release];
	[fg->composite release];
	[fg->plain release];
	[fg->copy release];
	[fg->hdrGui release];
	[fg->sampler release];
	[fg->presentQueue release];
	if (fg->worker)
		dispatch_release(fg->worker);
	pthread_cond_destroy(&fg->scheduleCond);
	pthread_mutex_destroy(&fg->scheduleMutex);
	free(fg);
}

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
static CVReturn tick(CVDisplayLinkRef link, const CVTimeStamp *now, const CVTimeStamp *next, CVOptionFlags flags,
					 CVOptionFlags *outFlags, void *user) {
	Fg *fg = user;
	double frequency = CVGetHostClockFrequency();
	if (frequency > 0 && next->videoTimeScale && next->videoRefreshPeriod) {
		fg->anchor = next->hostTime / frequency;
		fg->period = (double)next->videoRefreshPeriod / next->videoTimeScale;
	}
	return kCVReturnSuccess;
}

// Called on the renderer thread. A worker may already be waiting for a hidden layer's nextDrawable.
// Changing the generation invalidates its selection without waiting for the window to become visible.
void mcf_layer(Fg *fg, CAMetalLayer *layer) {
	CGDirectDisplayID display = layer ? mc_layer_display(layer) : 0;
	if (layer && !display)
		display = CGMainDisplayID();
	os_unfair_lock_lock(&fg->lock);
	BOOL changed = fg->layer != layer || display != fg->display;
	if (changed) {
		[fg->layer release];
		fg->layer = [layer retain];
		fg->display = display;
		fg->generation++;
	}
	os_unfair_lock_unlock(&fg->lock);
	if (!changed)
		return;
	if (fg->displayLink) {
		CVDisplayLinkStop(fg->displayLink);
		CVDisplayLinkRelease(fg->displayLink);
		fg->displayLink = NULL;
	}
	fg->period = fg->anchor = 0;
	pthread_mutex_lock(&fg->scheduleMutex);
	fg->lastShown = 0;
	pthread_mutex_unlock(&fg->scheduleMutex);
	if (!layer)
		return;
	if (CVDisplayLinkCreateWithCGDisplay(display, &fg->displayLink) != kCVReturnSuccess)
		return;
	CVDisplayLinkSetOutputCallback(fg->displayLink, tick, fg);
	CVDisplayLinkStart(fg->displayLink);
}
#pragma clang diagnostic pop

double mcf_now(void) {
	return CACurrentMediaTime();
}

void mcf_free(Fg *fg) {
	if (!fg)
		return;
	mcf_layer(fg, nil);
	releaseFg(fg);
}

static id<MTLComputePipelineState> compute(id<MTLDevice> d, id<MTLLibrary> lib, NSString *fn, NSError **err) {
	return [d newComputePipelineStateWithFunction:[[lib newFunctionWithName:fn] autorelease] error:err];
}

static id<MTLRenderPipelineState> render(id<MTLDevice> d, id<MTLLibrary> lib, NSString *vs, NSString *fs,
										 MTLPixelFormat format, NSError **err) {
	MTLRenderPipelineDescriptor *p = [[MTLRenderPipelineDescriptor new] autorelease];
	p.vertexFunction = [[lib newFunctionWithName:vs] autorelease];
	p.fragmentFunction = [[lib newFunctionWithName:fs] autorelease];
	p.colorAttachments[0].pixelFormat = format;
	return [d newRenderPipelineStateWithDescriptor:p error:err];
}

Fg *mcf_new(Ctx *ctx, char *err, int cap) {
	@autoreleasepool {
		id<MTLDevice> d = ctx->device;
#if FG_HAS_METALFX
		if (@available(macOS 26.0, *)) {
			if (![NSClassFromString(@"MTLFXFrameInterpolatorDescriptor")
					respondsToSelector:@selector(supportsDevice:)] ||
				![MTLFXFrameInterpolatorDescriptor supportsDevice:d]) {
				strlcpy(err, "MetalFX interpolation is unavailable on this device", cap);
				return NULL;
			}
		} else {
			strlcpy(err, "MetalFX interpolation requires macOS 26", cap);
			return NULL;
		}
#else
		strlcpy(err, "This build requires a macOS 26 SDK for MetalFX interpolation", cap);
		return NULL;
#endif
		NSError *e = nil;
		id<MTLLibrary> lib = [d newLibraryWithSource:fgSource options:nil error:&e];
		if (!lib) {
			strlcpy(err, e.localizedDescription.UTF8String ?: "Metal shader compilation failed", cap);
			return NULL;
		}
		Fg *fg = calloc(1, sizeof(Fg));
		if (!fg) {
			[lib release];
			strlcpy(err, "Could not allocate interpolator state", cap);
			return NULL;
		}
		atomic_init(&fg->references, 1);
		pthread_cond_init(&fg->scheduleCond, NULL);
		pthread_mutex_init(&fg->scheduleMutex, NULL);
		fg->motionPipeline = compute(d, lib, @"fg_motion", &e);
		fg->objectMotionPipeline = compute(d, lib, @"fg_motion_objects", NULL);
		fg->capture = compute(d, lib, @"fg_capture", &e);
		fg->displayFormat = mc_xdr_on() ? MTLPixelFormatRGBA16Float : MTLPixelFormatBGRA8Unorm;
		fg->composite = render(d, lib, @"fg_vs", @"fg_composite", fg->displayFormat, &e);
		if (mc_xdr_on())
			fg->hdrGui = render(d, lib, @"fg_vs", @"fg_hdr_gui", fg->displayFormat, &e);
		fg->plain = render(d, lib, @"fg_vs", @"fg_plain", fg->displayFormat, &e);
		fg->copy = render(d, lib, @"fg_copy_vs", @"fg_plain", fg->displayFormat, &e);
		[lib release];
		MTLSamplerDescriptor *sd = [[MTLSamplerDescriptor new] autorelease];
		sd.minFilter = sd.magFilter = MTLSamplerMinMagFilterNearest;
		fg->sampler = [d newSamplerStateWithDescriptor:sd];
		fg->presentQueue = [d newCommandQueue];
		fg->worker = dispatch_queue_create(
			"mcopt.metalfx.present",
			dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
		if ((mc_xdr_on() && !fg->hdrGui) || !fg->motionPipeline || !fg->capture || !fg->composite || !fg->plain ||
			!fg->copy || !fg->sampler || !fg->presentQueue || !fg->worker) {
			strlcpy(err, e.localizedDescription.UTF8String ?: "Could not allocate interpolation pipelines", cap);
			mcf_free(fg);
			return NULL;
		}
		return fg;
	}
}

static id<MTLTexture> texture(id<MTLDevice> d, MTLPixelFormat f, int w, int h, MTLTextureUsage usage) {
	MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f
																				  width:w
																				 height:h
																			  mipmapped:NO];
	td.storageMode = MTLStorageModePrivate;
	td.usage = usage;
	return [d newTextureWithDescriptor:td];
}

int mcf_resize(Ctx *ctx, Fg *fg, int w, int h, int format, char *err, int cap) {
#if FG_HAS_METALFX
	if (@available(macOS 26.0, *)) {
		@autoreleasepool {
			mcf_layer(fg, nil);
			freeTextures(fg);
			MTLFXFrameInterpolatorDescriptor *fd = [[MTLFXFrameInterpolatorDescriptor new] autorelease];
			BOOL hdr = fg->displayFormat == MTLPixelFormatRGBA16Float;
			if (hdr)
				format = MTLPixelFormatRGBA16Float;
			fd.colorTextureFormat = fd.outputTextureFormat = format;
			fd.depthTextureFormat = MTLPixelFormatR32Float;
			fd.motionTextureFormat = MTLPixelFormatRG16Float;
			fd.inputWidth = fd.outputWidth = w;
			fd.inputHeight = fd.outputHeight = h;
			id<MTLDevice> d = ctx->device;
			id<MTLFXFrameInterpolator> fi = [fd newFrameInterpolatorWithDevice:d];
			if (!fi) {
				snprintf(err, cap, "MetalFX refused %dx%d (format %d)", w, h, format);
				return 0;
			}
			fg->interpolator = fi;
			MTLTextureUsage rw = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
			for (int i = 0; i < 2; i++)
				fg->color[i] =
					texture(d, format, w, h, rw | fi.colorTextureUsage | (hdr ? MTLTextureUsageRenderTarget : 0));
			fg->depth = texture(d, fd.depthTextureFormat, w, h, rw | fi.depthTextureUsage);
			fg->motion = texture(d, fd.motionTextureFormat, w, h, rw | fi.motionTextureUsage);
			fg->out = texture(d, format, w, h, MTLTextureUsageShaderRead | fi.outputTextureUsage);
			if (!fg->color[0] || !fg->color[1] || !fg->depth || !fg->motion || !fg->out) {
				freeTextures(fg);
				strlcpy(err, "Could not allocate MetalFX frame textures", cap);
				return 0;
			}
			fg->width = w;
			fg->height = h;
			return 1;
		}
	}
#endif
	strlcpy(err, "MetalFX interpolation requires macOS 26", cap);
	return 0;
}

typedef struct {
	simd_float4x4 inverse, previous;
	simd_uint4 info;
	simd_float4 bounds[96];
} FgObjectMotion;
void mcf_motion_objects(Enc *enc, Fg *fg, id<MTLTexture> source, const float *matrix, int width, int height,
						id<MTLTexture> material, id<MTLTexture> rasterDepth, const FgObjectMotion *objects) {
	struct {
		simd_float4x4 matrix;
		simd_float2 size, live;
	} p;
	memcpy(&p.matrix, matrix, sizeof(p.matrix));
	p.size = simd_make_float2(fg->width, fg->height);
	p.live = simd_make_float2(MAX(1, MIN(width, (int)source.width)), MAX(1, MIN(height, (int)source.height)));
	id<MTLComputeCommandEncoder> c = [mc_frame_cmd(enc) computeCommandEncoder];
	bool active=objects && objects->info.x && objects->info.x<=32 && material && rasterDepth && fg->objectMotionPipeline &&
				material.width>=p.live.x && material.height>=p.live.y && rasterDepth.width>=p.live.x && rasterDepth.height>=p.live.y;
	c.label = active ? @"MetalFX camera and object motion" : @"MetalFX camera motion";
	[c setComputePipelineState:active ? fg->objectMotionPipeline : fg->motionPipeline];
	if (active) {
		[c setTexture:material atIndex:3];
		[c setTexture:rasterDepth atIndex:4];
		[c setBytes:objects length:sizeof(*objects) atIndex:1];
	}
	[c setTexture:source atIndex:0];
	[c setTexture:fg->depth atIndex:1];
	[c setTexture:fg->motion atIndex:2];
	[c setBytes:&p length:sizeof(p) atIndex:0];
	[c dispatchThreads:MTLSizeMake(fg->width, fg->height, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
	[c endEncoding];
}
void mcf_motion(Enc *enc, Fg *fg, id<MTLTexture> source, const float *matrix, int width, int height) {
	mcf_motion_objects(enc,fg,source,matrix,width,height,nil,nil,NULL);
}
void mcf_capture(Enc *enc, Fg *fg, id<MTLTexture> color, id<MTLTexture> hand) {
	fg->current ^= 1;
	BOOL hdr = fg->displayFormat == MTLPixelFormatRGBA16Float;
	if (hdr && !mc_xdr_snapshot(mc_frame_cmd(enc), color, fg->color[fg->current]))
		return;
	if (hdr && !hand)
		return;
	uint32_t a[4] = {(uint32_t)fg->width, (uint32_t)fg->height, hand != nil, hdr};
	id<MTLComputeCommandEncoder> c = [mc_frame_cmd(enc) computeCommandEncoder];
	[c setLabel:@"framegen capture"];
	[c setComputePipelineState:fg->capture];
	[c setTexture:color atIndex:0];
	[c setTexture:fg->color[fg->current] atIndex:1];
	[c setTexture:hand ? hand : color atIndex:2];
	[c setTexture:fg->depth atIndex:3];
	[c setTexture:fg->motion atIndex:4];
	[c setBytes:a length:sizeof a atIndex:0];
	[c dispatchThreads:MTLSizeMake(fg->width, fg->height, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
	[c endEncoding];
}

static void releaseSlot(Fg *fg, int slot, BOOL skipped) {
	os_unfair_lock_lock(&fg->lock);
	fg->busy[slot] = NO;
	if (skipped)
		fg->dropped++;
	os_unfair_lock_unlock(&fg->lock);
}

static void recordPresent(Fg *fg, int kind, double target, double shown, double start, double done) {
	os_unfair_lock_lock(&fg->lock);
	BOOL distinct = shown > 0;
	for (long i = MAX(0L, fg->head - 16); distinct && i < fg->head; i++) {
		if (fg->log[i % FG_LOG].shown == shown)
			distinct = NO;
	}
	fg->log[fg->head++ % FG_LOG] = (FgPresent){target, shown, CACurrentMediaTime(), start, done, kind};
	if (!distinct)
		fg->dropped++;
	else if (kind)
		fg->generatedShown++;
	else
		fg->realShown++;
	os_unfair_lock_unlock(&fg->lock);
}

static void draw(id<MTLCommandBuffer> cb, Fg *fg, id<MTLRenderPipelineState> pipeline, id<MTLTexture> target,
				 id<MTLTexture> image, id<MTLTexture> black, id<MTLTexture> white, id<MTLTexture> realHdr,
				 NSString *name) {
	MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
	rp.colorAttachments[0].texture = target;
	rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
	rp.colorAttachments[0].storeAction = MTLStoreActionStore;
	id<MTLRenderCommandEncoder> r = [cb renderCommandEncoderWithDescriptor:rp];
	r.label = name;
	[r setRenderPipelineState:pipeline];
	[r setFragmentTexture:image atIndex:0];
	if (black) {
		[r setFragmentTexture:black atIndex:1];
		[r setFragmentTexture:white atIndex:2];
	}
	if (realHdr) {
		[r setFragmentTexture:fg->color[fg->current] atIndex:3];
		[r setFragmentTexture:realHdr atIndex:4];
	}
	[r setFragmentSamplerState:fg->sampler atIndex:0];
	[r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
	[r endEncoding];
}

static void show(Fg *fg, int slot, int kind, uint64_t epoch, double at, double period, double start, double done) {
	@autoreleasepool {
		os_unfair_lock_lock(&fg->lock);
		CAMetalLayer *layer = epoch == fg->generation ? [fg->layer retain] : nil;
		os_unfair_lock_unlock(&fg->lock);
		id<CAMetalDrawable> drawable = [layer nextDrawable];
		[layer release];
		if (!drawable || drawable.texture.pixelFormat != fg->displayFormat ||
			drawable.texture.width != fg->images[slot].width || drawable.texture.height != fg->images[slot].height) {
			releaseSlot(fg, slot, YES);
			return;
		}
		id<MTLCommandBuffer> cb = [fg->presentQueue commandBuffer];
		draw(cb, fg, fg->copy, drawable.texture, fg->images[slot], nil, nil, nil,
			 kind ? @"MetalFX display generated" : @"MetalFX display real");
		Fg *copyOwner = retainFg(fg);
		[cb addCompletedHandler:^(id<MTLCommandBuffer> completed) {
		  releaseSlot(copyOwner, slot, NO);
		  releaseFg(copyOwner);
		}];
		[cb commit];
		// A request issued earlier than the prior refresh can be latched one refresh early.
		double delay = at - 0.85 * period - CACurrentMediaTime();
		if (delay > 0.0005 && delay < 0.2) {
			mach_timebase_info_data_t tb;
			mach_timebase_info(&tb);
			mach_wait_until(mach_absolute_time() + (uint64_t)(delay * 1e9 * tb.denom / tb.numer));
		}
		[cb waitUntilScheduled];
		os_unfair_lock_lock(&fg->lock);
		if (epoch == fg->generation) {
			Fg *handlerOwner = retainFg(fg);
			[drawable addPresentedHandler:^(id<MTLDrawable> d) {
			  recordPresent(handlerOwner, kind, at, d.presentedTime, start, done);
			  releaseFg(handlerOwner);
			}];
			if (at > 0)
				[drawable presentAtTime:at - period * 0.5];
			else
				[drawable present];
		} else
			fg->dropped++;
		os_unfair_lock_unlock(&fg->lock);
	}
}

static void queuePair(Enc *enc, Fg *fg, int generated, int real, uint64_t epoch, double start, long serial) {
	Fg *owner = retainFg(fg);
	[mc_frame_cmd(enc) addCompletedHandler:^(id<MTLCommandBuffer> cb) {
	  double done = CACurrentMediaTime(), p = fg->period, anchor = fg->anchor, first = 0;
	  pthread_mutex_lock(&fg->scheduleMutex);
	  BOOL current = epoch == atomic_load(&fg->generation) && serial > fg->scheduledFrame;
	  if (!current) {
		  pthread_mutex_unlock(&fg->scheduleMutex);
		  releaseSlot(owner,generated,YES);
		  releaseSlot(owner,real,YES);
		  releaseFg(owner);
		  return;
	  }
	  if (p > 0 && anchor > 0) {
		  first = anchor + ceil((done + 0.002 - anchor) / p - 0.001) * p;
		  double next = fg->lastShown + p;
		  if (next > first && next < first + 4 * p)
			  first = anchor + round((next - anchor) / p) * p;
		  fg->lastShown = first + p;
	  }
	  fg->scheduledFrame = serial;
	  fg->scheduledFirst = first;
	  fg->work = done - start;
	  pthread_cond_broadcast(&fg->scheduleCond);
	  pthread_mutex_unlock(&fg->scheduleMutex);
	  if (cb.status == MTLCommandBufferStatusError) {
		  releaseSlot(fg, generated, YES);
		  releaseSlot(fg, real, YES);
		  releaseFg(owner);
		  return;
	  }
	  dispatch_async(fg->worker, ^{
		show(owner, generated, 1, epoch, first, p, start, done);
		show(owner, real, 0, epoch, first > 0 ? first + p : 0, p, start, done);
		releaseFg(owner);
	  });
	}];
}

#if FG_HAS_METALFX
API_AVAILABLE(macos(26.0))
static void interpolate(id<MTLCommandBuffer> cb, Fg *fg, float dt, float near, float far, float fov, float aspect, int reset) {
	id<MTLFXFrameInterpolator> fi = fg->interpolator;
	fi.colorTexture = fg->color[fg->current];
	fi.prevColorTexture = fg->color[fg->current ^ 1];
	fi.depthTexture = fg->depth;
	fi.motionTexture = fg->motion;
	fi.outputTexture = fg->out;
	fi.motionVectorScaleX = fg->width;
	fi.motionVectorScaleY = fg->height;
	fi.deltaTime = dt;
	fi.nearPlane = near;
	fi.farPlane = far;
	fi.fieldOfView = fov;
	fi.aspectRatio = aspect;
	fi.jitterOffsetX = fi.jitterOffsetY = 0;
	fi.depthReversed = YES;
	fi.shouldResetHistory = reset != 0;
	[fi encodeToCommandBuffer:cb];
}
#endif

long mcf_pair(Enc *enc, Fg *fg, id<MTLTexture> real, id<MTLTexture> black, id<MTLTexture> white, float dt, float near,
			  float far, float fov, float aspect, int reset, double start) {
#if FG_HAS_METALFX
	if (@available(macOS 26.0, *)) {
		@autoreleasepool {
			int a = -1, b = -1;
			os_unfair_lock_lock(&fg->lock);
			uint64_t epoch = fg->generation;
			if (fg->layer)
				for (int i = 0; i < FG_RING; i++) {
					if (fg->busy[i])
						continue;
					if (a < 0)
						a = i;
					else {
						b = i;
						break;
					}
				}
			if (b >= 0) {
				fg->busy[a] = fg->busy[b] = YES;
				fg->rendered++;
			}
			os_unfair_lock_unlock(&fg->lock);
			if (b < 0)
				return 0;
			int slots[2] = {a, b};
			for (int i = 0; i < 2; i++) {
				int slot = slots[i];
				id<MTLTexture> image = fg->images[slot];
				if (image.width == real.width && image.height == real.height)
					continue;
				[image release];
				fg->images[slot] = texture(enc->ctx->device, fg->displayFormat, (int)real.width, (int)real.height,
										   MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
				if (!fg->images[slot]) {
					releaseSlot(fg, a, YES);
					releaseSlot(fg, b, YES);
					return 0;
				}
			}
			id<MTLCommandBuffer> cb = mc_frame_cmd(enc);
			interpolate(cb,fg,dt,near,far,fov,aspect,reset);
			BOOL hdr = fg->displayFormat == MTLPixelFormatRGBA16Float;
			if (hdr) {
				if (!mc_xdr_compose(cb, real, fg->images[b], 1)) {
					releaseSlot(fg, a, YES);
					releaseSlot(fg, b, YES);
					return 0;
				}
			} else
				draw(cb, fg, fg->plain, fg->images[b], real, nil, nil, nil, @"MetalFX real with HUD");
			id<MTLRenderPipelineState> composite = black ? (hdr ? fg->hdrGui : fg->composite) : fg->plain;
			draw(cb, fg, composite, fg->images[a], fg->out, black, white, hdr && black ? fg->images[b] : nil,
				 @"MetalFX generated with latest HUD");
			long serial = ++fg->nextFrame;
			queuePair(enc, fg, a, b, epoch, start, serial);
			return serial;
		}
	}
#endif
	return 0;
}

int mcf_schedule(Fg *fg, long serial, double out[3]) {
	struct timespec deadline;
	clock_gettime(CLOCK_REALTIME, &deadline);
	deadline.tv_nsec += 100000000L;
	if (deadline.tv_nsec >= 1000000000L) {
		deadline.tv_sec++;
		deadline.tv_nsec -= 1000000000L;
	}
	pthread_mutex_lock(&fg->scheduleMutex);
	while (fg->scheduledFrame < serial)
		if (pthread_cond_timedwait(&fg->scheduleCond, &fg->scheduleMutex, &deadline))
			break;
	int ok = fg->scheduledFrame == serial;
	out[0] = fg->scheduledFirst;
	out[1] = fg->period;
	out[2] = fg->work;
	pthread_mutex_unlock(&fg->scheduleMutex);
	return ok;
}

void mcf_counts(Fg *fg, int64_t out[4]) {
	os_unfair_lock_lock(&fg->lock);
	out[0] = fg->rendered;
	out[1] = fg->realShown;
	out[2] = fg->generatedShown;
	out[3] = fg->dropped;
	fg->rendered = fg->realShown = fg->generatedShown = fg->dropped = 0;
	os_unfair_lock_unlock(&fg->lock);
}

int mcf_log_read(Fg *fg, long *from, double *out, int max) {
	os_unfair_lock_lock(&fg->lock);
	if (*from < fg->head - FG_LOG)
		*from = fg->head - FG_LOG;
	int n = 0;
	for (; *from < fg->head && n < max; (*from)++, n++) {
		FgPresent p = fg->log[*from % FG_LOG];
		double *o = out + n * 6;
		o[0] = p.kind;
		o[1] = p.target;
		o[2] = p.shown;
		o[3] = p.handler;
		o[4] = p.start;
		o[5] = p.done;
	}
	os_unfair_lock_unlock(&fg->lock);
	return n;
}
