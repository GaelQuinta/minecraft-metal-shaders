// Copyright 2026 mcopt-shade contributors
//
// Licensed under the Apache License, Version 2.0 (the "License"); you may not use this file except in compliance with the
// License. You may obtain a copy of the License at http://www.apache.org/licenses/LICENSE-2.0. Unless required by applicable
// law or agreed to in writing, software distributed under the License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES
// OR CONDITIONS OF ANY KIND, either express or implied. See the License for the specific language governing permissions and
// limitations under the License.
//
// See ssgicheck.sh. No game classes. Render both the depth input and the independent
// cosine reference from the same geometry. The reference also sees hidden faces.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <simd/simd.h>
#include <math.h>

enum { W = 320, H = 240, N = W * H / 4, RAYS = 2048, FRAMES = 64 };
enum { WALL, ROOM, RED, PLANE, TREE, SCENES, CHANNEL=SCENES, GRASS, ENTRY, END };
static const char *names[] = {"floor-wall","door","red-white","open","canopy","channel","grass","entry"};
typedef struct { float inverse[16], previous[16], size[4], sampling[4]; } AoParams;
typedef simd_float3 V;
typedef simd_half4 Sample;
typedef struct { V lo, hi, colour; } Box;
typedef struct { Box boxes[12]; int count; float pitch, yaw; V sun; } Scene;
// At game resolution take a regular subset of white face receivers. Keep all depth and colour samples.
enum { GW=2048, GH=1152, GN=GW*GH/4 };
static V truth[GN], albedo[N];
static BOOL receiver[N];
static Sample result[GN], direct[W*H];
static int failures;

static void check(const char *what, BOOL ok, double value) {
	printf("%s SSGI %s %.6f\n", ok ? "OK" : "FAIL", what, value);
	if (!ok) failures++;
}

static void add(Scene *s, V lo, V hi, V colour) {
	s->boxes[s->count++] = (Box){lo, hi, colour};
}

static Scene makeScene(int id) {
	Scene s = {.pitch = .25f, .sun = simd_normalize((V){.55,1,.001})};
	V white = {.82,.82,.82}, red = {.85,.04,.02}, grass = {.18,.58,.11};
	// Linear material proxies, a unit sun and the same sky as the small scenes. Eye 1.62 above the floor.
	if (id==CHANNEL) {
		s.pitch=0;
		s.sun=simd_normalize((V){.768,.555,.320});
		add(&s,(V){-2,-2.62,1},(V){2,-1.62,14},(V){.045,.045,.045});
		add(&s,(V){-2,-1.62,1},(V){-1,3.38,14},(V){.33,.01,.008});
		add(&s,(V){1,-1.62,1},(V){2,.38,14},white);
		return s;
	}
	if (id==GRASS) {
		s.pitch=15*M_PI/180;
		s.sun=simd_normalize((V){.0001,.866,-.5});
		add(&s,(V){-6,-2.62,-7},(V){6,-1.62,6},(V){.115,.245,.052});
		add(&s,(V){-6,-1.62,4},(V){6,3.38,5},white);
		return s;
	}
	if (id==ENTRY) {
		s.pitch=14*M_PI/180;
		s.yaw=18*M_PI/180;
		s.sun=simd_normalize((V){.384,.665,.641});
		V dark={.045,.045,.045};
		add(&s,(V){-1.3,-2.62,2},(V){3.7,-1.62,11},(V){.72,.13,.006});
		add(&s,(V){2.7,-1.62,-2},(V){3.7,2.38,6},white);
		add(&s,(V){-2.3,3.38,-3},(V){5.7,4.38,6},dark);
		add(&s,(V){-.3,1.38,5},(V){2.7,3.38,6},dark);
		add(&s,(V){-2.3,-1.62,5},(V){-.3,3.38,6},dark);
		add(&s,(V){-2.3,-1.62,-3},(V){-1.3,3.38,5},dark);
		add(&s,(V){-1.3,-2.62,-3},(V){3.7,-1.62,2},dark);
		return s;
	}
	add(&s,(V){-100,-3,-10},(V){100,-1.62,100},id == WALL || id == TREE ? grass : white);
	switch (id) {
		case WALL:
			add(&s,(V){-10,-1.62,5},(V){10,5,6},white);
			break;
		case ROOM:
			s.sun = simd_normalize((V){.001,.85,1});
			add(&s,(V){-4,-1.62,5},(V){-1,2,5.3},white);
			add(&s,(V){1,-1.62,5},(V){4,2,5.3},white);
			add(&s,(V){-1,.9,5},(V){1,2,5.3},white);
			add(&s,(V){-4,2,-2},(V){4,3,5.3},white);
			add(&s,(V){-5,-1.62,-2},(V){-4,3,5.3},white);
			add(&s,(V){4,-1.62,-2},(V){5,3,5.3},white);
			break;
		case RED:
			add(&s,(V){-1.25,-1.62,3},(V){-.25,-.62,4},red);
			add(&s,(V){.25,-1.62,3},(V){1.25,-.62,4},white);
			break;
		case TREE:
			s.pitch = .12;
			add(&s,(V){-.5,-1.62,5},(V){.5,.38,6},(V){.4,.2,.1});
			add(&s,(V){-2,.38,3.5},(V){2,2.38,7.5},grass);
			break;
	}
	return s;
}
static inline float intersect(Box box, V origin, V inv, V *normal) {
	V a = (box.lo-origin)*inv, b = (box.hi-origin)*inv;
	V nearAxis = simd_min(a,b);
	float t = simd_reduce_max(nearAxis);
	if (t <= 0 || t > simd_reduce_min(simd_max(a,b))) return INFINITY;
	if (normal) {
		int k = t == nearAxis.x ? 0 : t == nearAxis.y ? 1 : 2;
		*normal = (V){0,0,0};
		(*normal)[k] = inv[k] < 0 ? 1 : -1;
	}
	return t;
}

// Unit white sun and a dim isotropic sky. Cast shadow rays at the actual secondary intersection,
// independently of visibility from the eye. The reference is irradiance / pi before receiver albedo.
static inline V lit(const Scene *s, int owner, V p, V n) {
	float cosine = fmaxf(0,simd_dot(n,s->sun));
	for (int i=0; cosine>0 && i<s->count; ++i)
		if (i!=owner && isfinite(intersect(s->boxes[i],p+n*.0001f,1.f/s->sun,NULL))) cosine=0;
	return s->boxes[owner].colour * (.035f + cosine);
}

static AoParams renderScene(int id, int w, int h, float *depth, Sample *colour, BOOL reference) {
	Scene s = makeScene(id);
	BOOL large=id>=CHANNEL;
	float radius=4.f;
	float c=cosf(s.pitch), sn=sinf(s.pitch), ca=cosf(s.yaw), sa=sinf(s.yaw);
	float sy=large ? tanf(35*M_PI/180) : (float)h/w;
	float sx=sy*w/h;
	V up={sa*sn,c,ca*sn}, forward={sa*c,-sn,ca*c}, right={ca,0,-sa};
	AoParams a = {
		.inverse = {ca*sx,0,-sa*sx,0, sa*sn*sy,c*sy,ca*sn*sy,0, 0,0,0,20, sa*c,-sn,ca*c,0},
		.previous = {ca/sx,sa*sn/sy,0,sa*c, 0,c/sy,0,-sn, -sa/sx,ca*sn/sy,0,ca*c, 0,0,.05,0},
		.size = {w,h,0,0}
	};
	static V directions[RAYS];
	for (int i=0; reference && i<RAYS; i++) {
		float r2 = (i+.5f)/RAYS, phi = 2.39996323f*i + .71f;
		directions[i] = (V){sqrtf(r2)*cosf(phi),sqrtf(r2)*sinf(phi),sqrtf(1-r2)};
	}
	dispatch_apply(h,dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0),^(size_t y) {
		for (int x=0; x<w; ++x) {
			V ray = forward + up * ((2.f*y+1-h)*sy/h) + right * ((2.f*x+1-w)*sx/w);
			float closest = INFINITY;
			int owner = -1;
			V normal = {0,0,0};
			for (int j=0; j<s.count; j++) {
				V n;
				float t = intersect(s.boxes[j],(V){0,0,0},1.f/ray,&n);
				if (t < closest) { normal = n; closest = t; owner = j; }
			}
			depth[y*w+x] = .05f / closest;
			V rgb = owner<0 ? (V){20,20,20} : lit(&s,owner,closest*ray,normal);
			colour[y*w+x] = (Sample){rgb.x,rgb.y,rgb.z,1};
			if ((!large && w!=W) || !(x&1) || !(y&1)) continue;
			int k = (y/2)*(w/2)+x/2;
			truth[k] = (V){-1,-1,-1};
			// Only the white face across the gap can tell us whether the red block lights its neighbour.
			if (large) {
				if (!reference || (x&7)!=1 || (y&7)!=1) continue;
				V hit=ray*closest;
				if (id==CHANNEL && !(owner==2 && normal.x<0 && hit.z>2 && hit.z<8)) continue;
				if (id==GRASS && !(owner==1 && normal.z<0 && hit.y<-.62 && fabsf(hit.x)<3)) continue;
				if (id==ENTRY && !(owner==1 && normal.x<0 && hit.z>3 && hit.z<5 && hit.y<.38)) continue;
			} else receiver[k] = id==RED && owner==2 && normal.x<0;
			if (closest>128) continue;
			if (!large) albedo[k] = s.boxes[owner].colour;
			if (!reference) continue;
			V p = closest*ray + normal*.0001f;
			int nearby[12], count=0;
			for (int j=0; j<s.count; ++j) if (j!=owner) {
				Box box = s.boxes[j];
				V d = simd_clamp(p,box.lo,box.hi)-p;
				if (simd_dot(d,d)<radius*radius) nearby[count++]=j;
			}
			V sum = {0,0,0};
			for (int i=0; count && i<RAYS; ++i) {
				V v = directions[i];
				V d = normal*v.z + normal.yzx*v.x + normal.zxy*v.y;
				float end=radius;
				int hit=-1;
				V face={0,0,0};
				for (int j=0; j<count; ++j) {
					V n;
					float t = intersect(s.boxes[nearby[j]],p,1.f/d,&n);
					if (t<end) { end=t; hit=nearby[j]; face=n; }
				}
				if (hit>=0) sum += lit(&s,hit,p+d*end,face);
			}
			truth[k]=sum/RAYS;
		}
	});
	return a;
}

static id<MTLDevice> dev;
static id<MTLCommandQueue> queue;
static NSString *root;
typedef id<MTLTexture> Texture;
typedef id<MTLRenderPipelineState> Pipeline;
typedef id<MTLCommandBuffer> Command;
typedef struct {
	char label[48];
	int tier, wide;
	Pipeline main, filter;
	id<MTLComputePipelineState> pre, bounds;
	Texture table;
	double times[7], error, bias;
} Method;

static void complete(Command cb) {
	[cb commit];
	[cb waitUntilCompleted];
	if (cb.error) { NSLog(@"FAIL SSGI draw %@", cb.error); exit(1); }
}

static Texture texture(int w, int h, MTLPixelFormat format, int mips, BOOL shared) {
	MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:w height:h mipmapped:NO];
	td.storageMode = shared ? MTLStorageModeShared : MTLStorageModePrivate;
	td.usage = MTLTextureUsageShaderRead;
	if (format != MTLPixelFormatDepth32Float)
		td.usage |= format == MTLPixelFormatRG16Float || format == MTLPixelFormatRGBA16Float ? MTLTextureUsageRenderTarget : MTLTextureUsageShaderWrite;
	td.mipmapLevelCount = mips;
	Texture t = [dev newTextureWithDescriptor:td];
	if (!t) { NSLog(@"FAIL SSGI texture"); exit(1); }
	return t;
}

static NSString *source(NSString *name) {
	NSString *s = [NSString stringWithContentsOfFile:[root stringByAppendingPathComponent:name] encoding:NSUTF8StringEncoding error:NULL];
	if (!s) { NSLog(@"FAIL SSGI source %@", name); exit(1); }
	return s;
}

static Pipeline pipeline(id<MTLLibrary> lib, NSString *name, MTLPixelFormat format) {
	NSError *error = nil;
	MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
	pd.vertexFunction = [lib newFunctionWithName:@"ao_vs"];
	pd.fragmentFunction = [lib newFunctionWithName:name];
	pd.colorAttachments[0].pixelFormat = format;
	if (format == MTLPixelFormatRG16Float) pd.colorAttachments[1].pixelFormat = MTLPixelFormatRGBA16Float;
	Pipeline p = [dev newRenderPipelineStateWithDescriptor:pd error:&error];
	if (!p) { NSLog(@"FAIL SSGI pipeline %@ %@", name, error); exit(1); }
	return p;
}

static id<MTLComputePipelineState> compute(id<MTLLibrary> lib, NSString *name) {
	NSError *error = nil;
	id<MTLComputePipelineState> p = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:name] error:&error];
	if (!p) { NSLog(@"FAIL SSGI kernel %@ %@", name, error); exit(1); }
	return p;
}

static Method method(id<MTLLibrary> lib, const char *name, int tier, BOOL march, BOOL filter) {
	Method m = {0};
	snprintf(m.label,sizeof(m.label),"%s",name);
	m.tier = tier;
	m.main = pipeline(lib, march ? @"march_fs" : @"ssgi_fs", MTLPixelFormatRG16Float);
	if (filter) m.filter = pipeline(lib, @"ssgi_filter", MTLPixelFormatRGBA16Float);
	m.pre = compute(lib, @"cortao_pre");
	if (march) m.bounds = compute(lib, @"march_bounds");
	m.table = texture(24,384,MTLPixelFormatR32Uint,1,NO);
	Command cb = [queue commandBuffer];
	id<MTLComputeCommandEncoder> c = [cb computeCommandEncoder];
	[c setComputePipelineState:compute(lib, @"cortao_table")];
	[c setTexture:m.table atIndex:0];
	[c dispatchThreads:MTLSizeMake(24,384,1) threadsPerThreadgroup:MTLSizeMake(8,8,1)];
	[c endEncoding];
	complete(cb);
	return m;
}

typedef struct {
	int w,h;
	Texture depth, dh, scene, surface, bounds, ao[2], history[2], filtered;
	id<MTLBuffer> upload;
	float exposure;
} Targets;

static Targets targets(int w, int h, BOOL shared) {
	Targets t = {0};
	t.w = w; t.h = h;
	t.upload = [dev newBufferWithLength:w*h*4 options:MTLResourceStorageModeShared];
	t.depth = texture(w,h,MTLPixelFormatDepth32Float,1,NO);
	t.scene = texture(w,h,MTLPixelFormatRGBA16Float,1,YES);
	t.surface = texture(w/2,h/2,MTLPixelFormatR32Uint,3,NO);
	t.bounds = texture(w/8,h/8,MTLPixelFormatRG32Float,1,NO);
	for (int i=0; i<2; i++) {
		t.ao[i] = texture(w/2,h/2,MTLPixelFormatRG16Float,1,NO);
		t.history[i] = texture(w/2,h/2,MTLPixelFormatRGBA16Float,1,shared);
	}
	t.filtered = texture(w/2,h/2,MTLPixelFormatRGBA16Float,1,shared);
	return t;
}

static AoParams prepare(Targets *t, int scene, BOOL reference) {
	Sample *pixels = t->w==W ? direct : malloc(t->w*t->h*sizeof(Sample));
	AoParams a = renderScene(scene,t->w,t->h,t->upload.contents,pixels,reference);
	if (t->dh) {
		// Move the right half to the linear depth texture, retaining the same composite colour.
		float *depth=t->upload.contents;
		static float lod[H][W];
		for (int y=0; y<H; ++y) for (int x=W/2; x<W; ++x) {
			float d=depth[y*W+x];
			lod[y][x]=d>0 ? 1.f/(20.f*d) : 0;
			depth[y*W+x]=0;
		}
		[t->dh replaceRegion:MTLRegionMake2D(0,0,W,H) mipmapLevel:0 withBytes:lod bytesPerRow:W*4];
	}
	t->exposure=1;
	[t->scene replaceRegion:MTLRegionMake2D(0,0,t->w,t->h) mipmapLevel:0 withBytes:pixels bytesPerRow:t->w*sizeof(Sample)];
	if (pixels!=direct) free(pixels);
	Command cb = [queue commandBuffer];
	id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
	[blit copyFromBuffer:t->upload sourceOffset:0 sourceBytesPerRow:4*t->w sourceBytesPerImage:4*t->w*t->h
		sourceSize:MTLSizeMake(t->w,t->h,1) toTexture:t->depth destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0,0,0)];
	[blit endEncoding];
	complete(cb);
	return a;
}

static Texture draw(Command cb, Targets *t, Method *m, AoParams a, int frame) {
	a.size[2] = frame ? t->w : 0;
	a.size[3] = frame ? t->h : 0;
	a.sampling[0] = fmodf(frame*.618034f,1);
	a.sampling[1] = fmodf(frame*.414214f,1);
	int radius = 4*16;
	a.sampling[2] += frame + (m->wide ? (radius + (m->wide==2 ? 256 : 0))*4096 : 0);
	a.sampling[3] = m->tier;
	id<MTLComputeCommandEncoder> c = [cb computeCommandEncoder];
	[c setComputePipelineState:m->pre];
	[c setTexture:t->depth atIndex:0];
	[c setTexture:t->surface atIndex:1];
	if (t->dh) [c setTexture:t->dh atIndex:2];
	[c setBytes:&a length:sizeof(a) atIndex:0];
	[c dispatchThreads:MTLSizeMake(t->w/2,t->h/2,1) threadsPerThreadgroup:MTLSizeMake(8,8,1)];
	if (m->bounds) {
		[c setComputePipelineState:m->bounds];
		[c setTexture:t->surface atIndex:0];
		[c setTexture:t->bounds atIndex:1];
		[c dispatchThreads:MTLSizeMake(t->w/8,t->h/8,1) threadsPerThreadgroup:MTLSizeMake(8,8,1)];
	}
	[c endEncoding];
	int i = frame&1;
	float gpu[48] = {[44] = t->exposure};
	MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
	rp.colorAttachments[0].texture = t->ao[i];
	rp.colorAttachments[0].storeAction = MTLStoreActionStore;
	rp.colorAttachments[1].texture = t->history[i];
	rp.colorAttachments[1].storeAction = MTLStoreActionStore;
	id<MTLRenderCommandEncoder> r = [cb renderCommandEncoderWithDescriptor:rp];
	[r setRenderPipelineState:m->main];
	[r setFragmentBytes:&a length:sizeof(a) atIndex:0];
	[r setFragmentBytes:gpu length:sizeof(gpu) atIndex:18];
	[r setFragmentTexture:t->surface atIndex:0];
	[r setFragmentTexture:t->ao[1-i] atIndex:1];
	[r setFragmentTexture:m->bounds ? t->bounds : m->table atIndex:2];
	[r setFragmentTexture:t->scene atIndex:3];
	[r setFragmentTexture:t->history[1-i] atIndex:4];
	[r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
	[r endEncoding];
	if (!m->filter) return t->history[i];
	rp.colorAttachments[0].texture = t->filtered;
	rp.colorAttachments[1].texture = nil;
	r = [cb renderCommandEncoderWithDescriptor:rp];
	[r setRenderPipelineState:m->filter];
	[r setFragmentBytes:&a length:sizeof(a) atIndex:0];
	[r setFragmentTexture:t->history[i] atIndex:0];
	[r setFragmentTexture:t->ao[i] atIndex:1];
	[r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
	[r endEncoding];
	return t->filtered;
}

static V readback(Texture texture) {
	[texture getBytes:result bytesPerRow:sizeof(Sample)*W/2 fromRegion:MTLRegionMake2D(0,0,W/2,H/2) mipmapLevel:0];
	V sum={0,0,0};
	for (int i=0; i<N; i++) {
		Sample h=result[i];
		for (int j=0; j<3; ++j) if (!(h.w>=0 && h.w<=1.001 && h[j]>=0 && h[j]<=6.01*h.w+.001)) {
			check("finite bounded light",NO,h[j]); return sum;
		}
		sum+=(V){h.x,h.y,h.z};
	}
	return sum/N;
}

// Exercise the joint draw, temporal accumulation and depth-weighted spatial filter across a DH seam.
static void dhGate(Targets *t, Method *base, Method *dh) {
	static Sample continuous[N];
	for (int split=0; split<=1; ++split) {
		if (split) t->dh=texture(W,H,MTLPixelFormatR32Float,1,YES);
		AoParams a=prepare(t,WALL,NO);
		Command cb=[queue commandBuffer];
		Texture tex=nil;
		for (int f=0; f<FRAMES; ++f) tex=draw(cb,t,split ? dh : base,a,f);
		complete(cb);
		readback(tex);
		if (!split) memcpy(continuous,result,sizeof(continuous));
	}
	double green=0, delta=0;
	for (int i=0; i<N; ++i) {
		if (i%(W/2)>=W/4) green+=result[i].y;
		for (int j=0; j<4; ++j) delta+=fabs(result[i][j]-continuous[i][j]);
	}
	check("DH filtered green bounce",green/(N/2)>.004,green/(N/2));
	check("DH split vs continuous mean absolute RGBA error",delta/(4*N)<.0001,delta/(4*N));

	// The joint pass stores receiver depth in G. Bounce alone skips receivers from 80 on.
	Targets range=*t;
	range.ao[0]=texture(W/2,H/2,MTLPixelFormatRG16Float,1,YES);
	AoParams a=prepare(&range,WALL,NO);
	static float z[H][W];
	for (int y=0; y<H; ++y) for (int x=W/2; x<W; ++x)
		z[y][x]=x<5*W/8 ? 79 : x<6*W/8 ? 80 : x<7*W/8 ? 82 : 128;
	[range.dh replaceRegion:MTLRegionMake2D(0,0,W,H) mipmapLevel:0 withBytes:z bytesPerRow:W*4];
	for (int only=0; only<=1; ++only) {
		a.sampling[2]=only<<21;
		Command cb=[queue commandBuffer];
		draw(cb,&range,dh,a,0);
		complete(cb);
		simd_half2 row[W/2];
		[range.ao[0] getBytes:row bytesPerRow:sizeof(row) fromRegion:MTLRegionMake2D(0,H/4,W/2,1) mipmapLevel:0];
		int bad=0;
		for (int x=W/4; x<W/2; ++x) {
			float depth=z[H/2][2*x+1];
			if (row[x].y!=(only && depth>=80 ? 0 : depth)) ++bad;
		}
		check(only ? "DH bounce-only cutoff errors" : "DH joint receiver depth errors",bad==0,bad);
	}
	t->dh=nil;
}

static void gate(Targets *t, Method *m) {
	printf("SSGI %s\n",m->label);
	for (int scene=0; scene<SCENES; ++scene) @autoreleasepool {
		AoParams a = prepare(t,scene,NO);
		Command cb=[queue commandBuffer];
		Texture tex=nil;
		for (int f=0; f<FRAMES; ++f) tex=draw(cb,t,m,a,f);
		complete(cb);
		V mean=readback(tex);
		switch (scene) {
			case PLANE: check("open ground",simd_reduce_max(mean)<.0001,mean.y); break;
			case WALL: check("green floor on wall",mean.y>mean.x*1.5 && mean.y>.004,mean.y); break;
			case ROOM: check("daylight in room",mean.x>.001,mean.x); break;
			case RED: {
				double tint=0;
				int count=0;
				for (int k=0; k<N; ++k) if (receiver[k]) {
					tint+=result[k].x-result[k].z;
					count++;
				}
				check("red on white face",count>0 && tint/count>.005,tint/count);
				break;
			}
			case TREE: check("canopy",mean.y>.0001,mean.y); break;
		}
	}
	// At maximum gain compare a four-stop exposure step against an otherwise identical fixed
	// exposure sequence at every frame. Test convergence separately after the slower RGB history settles.
	static Sample pixels[W*H];
	enum { length=384 };
	double control[length], maxDelta=0;
	AoParams a;
	for (int step=0; step<=1; ++step) {
		a=prepare(t,WALL,NO);
		double early=0, warm=0, middle=0, end=0;
		for (int f=0; f<length; ++f) @autoreleasepool {
			if (f) {
				t->exposure=step && f>=64 ? .0625f : 1;
				for (int y=0; y<H; ++y) for (int x=0; x<W; ++x) {
					int i=y*W+x,k=(y/2)*(W/2)+x/2;
					pixels[i]=direct[i];
					float gain=fminf(2.f,.95f/fmaxf(.001f,result[k].w));
					for (int j=0; j<3; ++j)
						pixels[i][j]=t->exposure*(direct[i][j]+gain*albedo[k][j]*result[k][j]);
				}
				[t->scene replaceRegion:MTLRegionMake2D(0,0,W,H) mipmapLevel:0 withBytes:pixels bytesPerRow:W*sizeof(Sample)];
			}
			Command cb=[queue commandBuffer];
			Texture tex=draw(cb,t,m,a,f);
			complete(cb);
			double v=readback(tex).y;
			if (!step) control[f]=v;
			else maxDelta=fmax(maxDelta,fabs(v-control[f])/fmax(control[f],1e-6));
			if (f>=48 && f<64) early+=v;
			if (f>=112 && f<128) warm+=v;
			if (f>=160 && f<192) middle+=v;
			if (f>=length-32) end+=v;
		}
		printf("SSGI %s green 113-128 / 49-64 %.6f\n",step ? "step" : "fixed",warm/early);
		check("feedback late / settled green",middle>0 && fabs(end/middle-1)<.04,end/middle);
	}
	check("exposure step vs fixed worst relative error",maxDelta<.002,maxDelta);

	// Black source isolates history. First keep the old depth, then double previous clip w
	// without moving the projected UV. Only the first frame should retain any of the light.
	memset(pixels,0,sizeof(pixels));
	[t->scene replaceRegion:MTLRegionMake2D(0,0,W,H) mipmapLevel:0 withBytes:pixels bytesPerRow:W*sizeof(Sample)];
	for (int f=length; f<=length+1; ++f) {
		if (f==length+1) for (int j=0; j<16; ++j) a.previous[j]*=2;
		Command cb=[queue commandBuffer];
		Texture tex=draw(cb,t,m,a,f);
		complete(cb);
		V kept=readback(tex);
		if (f==length) check("same depth retains light",kept.y>.005,kept.y);
		else check("depth jump drops light",simd_reduce_max(kept)<1e-5,kept.y);
	}
}

static void compareScene(Targets *t, int scene, Method *methods, int count) {
	BOOL large=scene>=CHANNEL;
	AoParams a = prepare(t,scene,YES);
	for (int k=0; k<count; k++) @autoreleasepool {
		Method *m = &methods[k];
		printf("%-10s %-16s",names[scene],m->label);
		Command cb = [queue commandBuffer];
		for (int f=0; f<FRAMES; f++) {
			Texture tex = draw(cb,t,m,a,f);
			if (f!=0 && f!=3 && f!=FRAMES-1) continue;
			complete(cb);
			if (large) [tex getBytes:result bytesPerRow:sizeof(Sample)*GW/2 fromRegion:MTLRegionMake2D(0,0,GW/2,GH/2) mipmapLevel:0];
			else readback(tex);
			V ref={0,0,0}, got={0,0,0};
			double cover=0;
			double err=0,bias=0,reference=0;
			int n=0;
			for (int i=0; i<(large ? GN : N); i++) {
				if (truth[i].x<0) continue;
				ref+=truth[i];
				cover+=result[i].w;
				got+=simd_make_float3(result[i].x,result[i].y,result[i].z);
				for (int j=0; j<3; ++j) {
					double d=result[i][j]-truth[i][j];
					err+=fabs(d);
					bias+=d;
					reference+=truth[i][j];
					n++;
				}
			}
			if (!n) { check("empty scene",NO,n); return; }
			printf("  %.6f %+.6f",err/n,bias/n);
			if (f==FRAMES-1 && large) {
				ref*=3.f/n;
				got*=3.f/n;
				if (m->wide) {
					int c=scene==GRASS ? 1 : 0;
					double ratio=got[c]/ref[c];
					if (!(ratio>(m->wide==2 ? .70 : .45) && ratio<1.15))
						check("receiver dominant channel vs reference",NO,ratio);
				}
				printf("  hit %.4f",cover*3/n);
				printf("  n=%d ref %.5f %.5f %.5f got %.5f %.5f %.5f",n/3,ref.x,ref.y,ref.z,got.x,got.y,got.z);
			} else if (f==FRAMES-1) {
				m->error+=err/n/SCENES;
				m->bias+=bias/n/SCENES;
				printf("   ref=%.6f",reference/n);
			} else cb=[queue commandBuffer];
		}
		printf("\n");
	}
}

static int ascending(const void *a, const void *b) {
	double x=*(const double*)a, y=*(const double*)b;
	return (x>y)-(x<y);
}

static void timings(Method *methods, int count) {
	Targets t = targets(2048,1152,NO);
	AoParams a = prepare(&t,ROOM,NO);
	// Warm all writers, then rotate the starting writer on every round. No CPU readback,
	// upload, allocation, compilation or table generation in the command-buffer interval.
	for (int round=-1; round<7; round++) for (int j=0; j<count; j++) @autoreleasepool {
		Method *m = &methods[(j+round+1)%count];
		Command cb = [queue commandBuffer];
		for (int f=0; f<32; f++) draw(cb,&t,m,a,f);
		complete(cb);
		double ms = (cb.GPUEndTime-cb.GPUStartTime)*1000/32;
		if (!(ms>0)) check("GPU timing",NO,ms);
		if (round>=0) m->times[round]=ms;
	}
	printf("SSGI 1024x576 room, median GPU ms (7 x 32), scene-mean MAE and signed bias at frame 64\n");
	for (int i=0; i<count; i++) {
		Method *m=&methods[i];
		qsort(m->times,7,sizeof(double),ascending);
		printf("%-20s %.5f ms [%.5f,%.5f]  %.6f %+.6f\n",m->label,m->times[3],m->times[0],m->times[6],m->error,m->bias);
	}
}

int main(int argc, const char **argv) {
	@autoreleasepool {
		BOOL compare = argc==4 && !strcmp(argv[3],"compare");
		BOOL dhOnly = argc==4 && !strcmp(argv[3],"dh");
		if (argc!=3 && !compare && !dhOnly) return 2;
		dev = MTLCreateSystemDefaultDevice();
		queue = [dev newCommandQueue];
		if (!queue) { fprintf(stderr,"FAIL SSGI needs Metal\n"); return 1; }
		root = @(argv[1]);
		printf("SSGI on %s\n",dev.name.UTF8String);
		NSMutableString *s = [source(@"ao.metal") mutableCopy];
		[s appendString:@"\n#define SSGI_PASS\n"];
		[s appendString:source(@"cortao.metal")];
		[s appendString:source(@"ssgi.metal")];
		root = @(argv[2]);
		if (compare) [s appendString:source(@"ssgimarch.metal")];
		MTLCompileOptions *options = [MTLCompileOptions new];
		options.languageVersion = MTLLanguageVersion3_0;
		options.mathMode = MTLMathModeFast;
		NSError *error = nil;
		id<MTLLibrary> lib = [dev newLibraryWithSource:s options:options error:&error];
		if (!lib) { NSLog(@"FAIL SSGI compile %@",error); return 1; }
		Method methods[12] = {0};
		int count=0;
		methods[count++]=method(lib,"mask4",0,NO,NO);
		methods[count++]=method(lib,"mask6+filter",1,NO,YES);
		methods[count++]=method(lib,"mask6",1,NO,NO);
		methods[count]=method(lib,"wide-low",1,NO,YES);
		methods[count++].wide=1;
		methods[count]=method(lib,"wide-normal",1,NO,YES);
		methods[count++].wide=2;
		if (compare) {
			methods[count++]=method(lib,"mask12",2,NO,NO);
			methods[count++]=method(lib,"mask4+filter",0,NO,YES);
			methods[count++]=method(lib,"mask12+filter",2,NO,YES);
			methods[count++]=method(lib,"march2+filter",0,YES,YES);
			methods[count++]=method(lib,"march4+filter",1,YES,YES);
			methods[count++]=method(lib,"march6+filter",2,YES,YES);
		}
		Targets t=targets(W,H,YES);
		if (compare) {
			printf("SSGI %d cosine rays, radius 4. RGB MAE bias at frames 1, 4, %d. Positive means too bright.\n",RAYS,FRAMES);
			for (int scene=0; scene<SCENES; scene++) compareScene(&t,scene,methods,count);
			Targets game=targets(GW,GH,YES);
			printf("SSGI game scale 70 deg vertical, radius 4 reference, white receivers only\n");
			for (int scene=CHANNEL; scene<END; scene++) compareScene(&game,scene,methods,5);
			timings(methods,count);
		} else {
			options.preprocessorMacros = @{@"CORTAO_DH": @1};
			id<MTLLibrary> dhLib = [dev newLibraryWithSource:s options:options error:&error];
			if (!dhLib) { NSLog(@"FAIL DH SSGI compile %@",error); return 1; }
			Method dh=method(dhLib,"DH wide-normal",1,NO,YES);
			dh.wide=2;
			dhGate(&t,&methods[count-1],&dh);
			if (dhOnly) return failures ? 1 : 0;
			methods[count]=method(lib,"standalone-low",0,NO,YES);
			methods[count++].wide=1;
			for (int i=0; i<count; i++) if (methods[i].wide) gate(&t,&methods[i]);
			Targets game=targets(GW,GH,YES);
			for (int scene=CHANNEL; scene<END; ++scene) compareScene(&game,scene,methods+3,2);
		}
		return failures ? 1 : 0;
	}
}
