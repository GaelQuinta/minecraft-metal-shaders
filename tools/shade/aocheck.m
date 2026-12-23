// Copyright 2026 mcopt-shade contributors
//
// Licensed under the Apache License, Version 2.0 (the "License"); you may not use this file except in compliance with the
// License. You may obtain a copy of the License at http://www.apache.org/licenses/LICENSE-2.0. Unless required by applicable
// law or agreed to in writing, software distributed under the License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES
// OR CONDITIONS OF ANY KIND, either express or implied. See the License for the specific language governing permissions and
// limitations under the License.
//
// See aocheck.sh. No game classes. Render both the depth input and the independent
// cosine reference from the same geometry. The reference also sees hidden faces.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <simd/simd.h>
#include <math.h>

enum { W = 320, H = 240, X = 200, N = W * H / 4, RAYS = 2048, FRAMES = 64 };
enum { PLANE, WALL, LIMIT, CORNER, STAIRS, GRAZE, POST, TREE, OVERHANG, SCENES, REPROJECT, REJECT };
static const char *names[] = {"plane","wall","thickness","corner","stairs","grazing","post","canopy","overhang"};
typedef struct { float inverse[16], previous[16], size[4], sampling[4]; } AoParams;
typedef struct { __fp16 visibility, z; } Sample;
typedef simd_float3 V;
typedef struct { V lo, hi; } Box;
typedef struct { Box boxes[12]; int count; float pitch; } Scene;
static float truth[SCENES][N];
static int failures;

static void check(const char *what, BOOL ok, double value) {
	printf("%s AO %s %.6f\n", ok ? "OK" : "FAIL", what, value);
	if (!ok) failures++;
}

static void add(Scene *s, V lo, V hi) {
	s->boxes[s->count++] = (Box){lo, hi};
}

static Scene makeScene(int id) {
	Scene s = {0};
	if (id <= CORNER || id >= REPROJECT) {
		float z = id == REJECT ? 8 : 6;
		add(&s, (V){-100,-100,z}, (V){100,100,z+1});
		// The original depth steps, modeled as thin screens spanning x=[200,232).
		if (id == WALL || id == LIMIT) {
			z -= id == WALL ? 1 : 1.51f;
			add(&s, (V){.25f*z,-100,z}, (V){.45f*z,100,z+.0001f});
		}
		if (id == CORNER) add(&s, (V){1.5,-100,.1}, (V){10,100,6});
		return s;
	}
	// Feet at y=-1.62. Projection uses +Z forward and input rows increasing along camera up.
	s.pitch = (id == GRAZE ? 10 : id == TREE ? 7 : 21) * M_PI / 180;
	add(&s, (V){-100,-3,-10}, (V){100,-1.62,100});
	if (id == STAIRS) {
		for (int i=0; i<4; i++) add(&s, (V){-2,-1.62,3+i}, (V){2,i-.62f,4+i});
	} else if (id == GRAZE) {
		add(&s, (V){-2,-1.62,7}, (V){2,-.62,8});
	} else if (id == POST) {
		// Centre on an odd full-resolution pixel so the fixed half-res sample sees it.
		float unit = 5.f / (W/2);
		add(&s, (V){unit,-1.62,5}, (V){2*unit,.38,5+unit});
	} else if (id == TREE) {
		add(&s, (V){-.5,-1.62,5}, (V){.5,.38,6});
		add(&s, (V){-2,.38,3.5}, (V){2,4.38,7.5});
	} else {
		add(&s, (V){-1,-1.62,5}, (V){1,-.62,6});
		add(&s, (V){-1,-.62,4}, (V){1,.38,6});
	}
	return s;
}

// Slab intersection. Only the closest primary hit needs a normal. Secondary directions
// start just outside the face, so the box that owns the receiver is never an occluder.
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

static AoParams renderScene(int id, int w, int h, float *depth, float *reference) {
	Scene s = makeScene(id);
	float c = cosf(s.pitch), sn = sinf(s.pitch), sy = (float)h/w;
	V up = {0,c,sn}, forward = {0,-sn,c};
	AoParams a = {
		.inverse = {1,0,0,0, 0,c*sy,sn*sy,0, 0,0,0,20, 0,-sn,c,0},
		.previous = {1,0,0,0, 0,c/sy,0,-sn, 0,sn/sy,0,c, id == REPROJECT ? 6.f*32/W : 0,0,.05,0},
		.size = {w,h,0,0}
	};
	static V directions[RAYS];
	if (reference) {
		for (int i=0; i<RAYS; i++) {
			float r2 = (i+.5f)/RAYS, phi = 2.39996323f*i + .71f;
			directions[i] = (V){sqrtf(r2)*cosf(phi),sqrtf(r2)*sinf(phi),sqrtf(1-r2)};
		}
	}
	dispatch_apply(h, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0), ^(size_t y) {
		for (int x=0; x<w; x++) {
			V ray = forward + up * ((2.f*y+1-h)/w);
			ray.x = (2.f*x+1-w)/w;
			float closest = INFINITY;
			int owner = -1;
			V normal = {0,0,0};
			for (int j=0; j<s.count; j++) {
				V n;
				float t = intersect(s.boxes[j], (V){0,0,0}, 1.f/ray, &n);
				if (t < closest) { normal = n; closest = t; owner = j; }
			}
			depth[y*w+x] = .05f / closest;
			if (!reference || !(x&1) || !(y&1)) continue;
			float *ref = reference + (y/2)*(w/2)+x/2;
			if (closest > 128) { *ref = -1; continue; }
			V p = closest*ray + normal*.00001f;
			Box nearby[12];
			int count = 0;
			for (int j=0; j<s.count; j++) if (j != owner) {
				Box box = s.boxes[j];
				V d = simd_clamp(p, box.lo, box.hi) - p;
				if (simd_dot(d,d) < 1.75f*1.75f) nearby[count++] = box;
			}
			int hits = 0;
			for (int i=0; count && i<RAYS; i++) {
				V v = directions[i];
				V d = normal * v.z + normal.yzx * v.x + normal.zxy * v.y;
				V inv = 1.f/d;
				for (int j=0; j<count; j++) {
					if (intersect(nearby[j], p, inv, NULL) <= 1.75f) { hits++; break; }
				}
			}
			*ref = 1.f - (float)hits/RAYS;
		}
	});
	return a;
}

// The sweep includes a small depth-aware spatial resolve applied to the accumulated
// visibility. Time its extra encoder and texture. Never feed the blurred result back.
static NSString *filterSource =
@"fragment half2 ao_filter(float4 p [[position]], texture2d<half> h [[texture(0)]]) {\n"
 " int2 q=int2(p.xy), end=int2(h.get_width(),h.get_height())-1; half2 a=h.read(uint2(q)).xy;\n"
 " float v=0, weight=0; for(int y=-1;y<=1;y++) for(int x=-1;x<=1;x++) {\n"
 " half2 b=h.read(uint2(clamp(q+int2(x,y),int2(0),end))).xy;\n"
 " float w=float((2-abs(x))*(2-abs(y)))*saturate(1.0-abs(float(a.y-b.y))*64.0/max(float(a.y),0.001));\n"
 " v+=b.x*w; weight+=w; } return half2(v/weight,a.y); }\n";

static id<MTLDevice> dev;
static id<MTLCommandQueue> queue;
static NSString *root;
typedef id<MTLTexture> Texture;
typedef id<MTLRenderPipelineState> Pipeline;
typedef id<MTLCommandBuffer> Command;
typedef struct {
	char label[48];
	int tier;
	Pipeline main, filter;
	id<MTLComputePipelineState> pre;
	Texture table;
	double times[7], error, bias;
} Method;

static void complete(Command cb) {
	[cb commit];
	[cb waitUntilCompleted];
	if (cb.error) { NSLog(@"FAIL AO draw %@", cb.error); exit(1); }
}

static Texture texture(int w, int h, MTLPixelFormat format, int mips, BOOL shared) {
	MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:w height:h mipmapped:NO];
	td.storageMode = shared ? MTLStorageModeShared : MTLStorageModePrivate;
	td.usage = MTLTextureUsageShaderRead;
	if (format != MTLPixelFormatDepth32Float)
		td.usage |= format == MTLPixelFormatRG16Float ? MTLTextureUsageRenderTarget : MTLTextureUsageShaderWrite;
	td.mipmapLevelCount = mips;
	Texture t = [dev newTextureWithDescriptor:td];
	if (!t) { NSLog(@"FAIL AO texture"); exit(1); }
	return t;
}

static NSString *source(NSString *name) {
	NSString *s = [NSString stringWithContentsOfFile:[root stringByAppendingPathComponent:name] encoding:NSUTF8StringEncoding error:NULL];
	if (!s) { NSLog(@"FAIL AO source %@", name); exit(1); }
	return s;
}

static Pipeline pipeline(id<MTLLibrary> lib, NSString *name, MTLPixelFormat format) {
	NSError *error = nil;
	MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
	pd.vertexFunction = [lib newFunctionWithName:@"ao_vs"];
	pd.fragmentFunction = [lib newFunctionWithName:name];
	pd.colorAttachments[0].pixelFormat = format;
	Pipeline p = [dev newRenderPipelineStateWithDescriptor:pd error:&error];
	if (!p) { NSLog(@"FAIL AO pipeline %@ %@", name, error); exit(1); }
	return p;
}

static id<MTLComputePipelineState> compute(id<MTLLibrary> lib, NSString *name) {
	NSError *error = nil;
	id<MTLComputePipelineState> p = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:name] error:&error];
	if (!p) { NSLog(@"FAIL AO kernel %@ %@", name, error); exit(1); }
	return p;
}

static Method buildMethod(const char *name, int tier, int rays, int samples, BOOL analytic, BOOL filter, BOOL dh) {
	Method m = {0};
	snprintf(m.label,sizeof(m.label),"%s",name);
	m.tier = tier;
	NSMutableString *s = [source(@"ao.metal") mutableCopy];
	if (samples) [s appendFormat:@"\n#define CORTAO_RAYS %d\n#define CORTAO_LOW %d\n#define CORTAO_NORMAL %d\n#define CORTAO_HIGH %d\n",rays,samples,samples,samples];
	if (analytic) [s appendString:@"\n#define CORTAO_ANALYTIC\n"];
	[s appendString:source(@"cortao.metal")];
	if (filter) [s appendString:filterSource];
	MTLCompileOptions *options = [MTLCompileOptions new];
	options.languageVersion = MTLLanguageVersion3_0;
	if (dh) options.preprocessorMacros = @{@"CORTAO_DH": @1};
	options.mathMode = MTLMathModeFast;
	NSError *error = nil;
	id<MTLLibrary> lib = [dev newLibraryWithSource:s options:options error:&error];
	if (!lib) { NSLog(@"FAIL AO compile %s %@",name,error); exit(1); }
	m.main = pipeline(lib, @"cortao_fs", MTLPixelFormatRG16Float);
	if (filter) m.filter = pipeline(lib, @"ao_filter", MTLPixelFormatRG16Float);
	pipeline(lib, @"ao_debug", MTLPixelFormatRGBA8Unorm);
	m.pre = compute(lib, @"cortao_pre");
	MTLPixelFormat format = rays == 8 ? MTLPixelFormatR8Uint : rays == 16 ? MTLPixelFormatR16Uint : MTLPixelFormatR32Uint;
	m.table = texture(24,384,format,1,NO);
	Command cb = [queue commandBuffer];
	id<MTLComputeCommandEncoder> c = [cb computeCommandEncoder];
	[c setComputePipelineState:compute(lib, @"cortao_table")];
	[c setTexture:m.table atIndex:0];
	[c dispatchThreads:MTLSizeMake(24,384,1) threadsPerThreadgroup:MTLSizeMake(8,8,1)];
	[c endEncoding];
	complete(cb);
	return m;
}

static Method method(const char *name, int tier, int rays, int samples, BOOL analytic, BOOL filter) {
	return buildMethod(name,tier,rays,samples,analytic,filter,NO);
}

typedef struct {
	int w,h;
	Texture depth, dh, surface, history[2], filtered;
	id<MTLBuffer> upload;
} Targets;

static Targets targets(int w, int h, BOOL shared) {
	Targets t = {0};
	t.w = w; t.h = h;
	t.upload = [dev newBufferWithLength:w*h*4 options:MTLResourceStorageModeShared];
	t.depth = texture(w,h,MTLPixelFormatDepth32Float,1,NO);
	t.surface = texture(w/2,h/2,MTLPixelFormatR32Uint,3,NO);
	for (int i=0; i<2; i++) t.history[i] = texture(w/2,h/2,MTLPixelFormatRG16Float,1,shared);
	t.filtered = texture(w/2,h/2,MTLPixelFormatRG16Float,1,shared);
	return t;
}

static void uploadDepth(Targets *t) {
	Command cb = [queue commandBuffer];
	id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
	[blit copyFromBuffer:t->upload sourceOffset:0 sourceBytesPerRow:4*t->w sourceBytesPerImage:4*t->w*t->h
		sourceSize:MTLSizeMake(t->w,t->h,1) toTexture:t->depth destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0,0,0)];
	[blit endEncoding];
	complete(cb);
}

static AoParams prepare(Targets *t, int scene, BOOL reference) {
	AoParams a = renderScene(scene,t->w,t->h,t->upload.contents,reference ? truth[scene] : NULL);
	uploadDepth(t);
	return a;
}

static void triangle(Command cb, Pipeline p, Texture target, Texture src, Texture previous, Texture table, AoParams *a) {
	MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
	rp.colorAttachments[0].texture = target;
	rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
	rp.colorAttachments[0].storeAction = MTLStoreActionStore;
	id<MTLRenderCommandEncoder> r = [cb renderCommandEncoderWithDescriptor:rp];
	[r setRenderPipelineState:p];
	if (a) [r setFragmentBytes:a length:sizeof(*a) atIndex:0];
	[r setFragmentTexture:src atIndex:0];
	if (previous) [r setFragmentTexture:previous atIndex:1];
	if (table) [r setFragmentTexture:table atIndex:2];
	[r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
	[r endEncoding];
}

static Texture draw(Command cb, Targets *t, Method *m, AoParams a, int frame) {
	a.size[2] = frame ? t->w : 0;
	a.size[3] = frame ? t->h : 0;
	a.sampling[0] = fmodf(frame*.618034f,1);
	a.sampling[1] = fmodf(frame*.414214f,1);
	a.sampling[2] = frame;
	a.sampling[3] = m->tier;
	if (m->pre) {
		id<MTLComputeCommandEncoder> c = [cb computeCommandEncoder];
		[c setComputePipelineState:m->pre];
		[c setTexture:t->depth atIndex:0];
		[c setTexture:t->surface atIndex:1];
		if (t->dh) [c setTexture:t->dh atIndex:2];
		[c setBytes:&a length:sizeof(a) atIndex:0];
		[c dispatchThreads:MTLSizeMake(t->w/2,t->h/2,1) threadsPerThreadgroup:MTLSizeMake(8,8,1)];
		[c endEncoding];
	}
	Texture dest = t->history[frame&1];
	triangle(cb,m->main,dest,m->pre ? t->surface : t->depth,t->history[1-(frame&1)],m->table,&a);
	if (m->filter) triangle(cb,m->filter,t->filtered,dest,nil,nil,NULL);
	return m->filter ? t->filtered : dest;
}

static Sample result[N], last[N];
static void readback(Texture texture) {
	[texture getBytes:result bytesPerRow:sizeof(Sample)*W/2 fromRegion:MTLRegionMake2D(0,0,W/2,H/2) mipmapLevel:0];
}

static void gate(Targets *t, Method *m) {
	printf("AO %s\n",m->label);
	int tests[] = {PLANE,WALL,LIMIT,CORNER,REPROJECT,REJECT};
	double wall=1;
	for (int i=0; i<6; i++) @autoreleasepool {
		int scene = tests[i];
		AoParams a = prepare(t,scene,NO);
		double sum=0,change=0,peak=0;
		int count=0,bad=0;
		int first = scene == REPROJECT ? FRAMES : scene == REJECT ? FRAMES+1 : 0;
		int end = first ? first+1 : FRAMES;
		Command cb = [queue commandBuffer];
		for (int frame=first; frame<end; frame++) {
			Texture tex = draw(cb,t,m,a,frame);
			if (frame < FRAMES-17) continue;
			complete(cb);
			readback(tex);
			if (frame >= FRAMES-16) {
				int right = X/2 - (first ? 8 : 0);
				for (int y=24; y<H/2-24; y++) for (int x=right-5; x<right; x++) {
					int k = y*W/2+x;
					float v = result[k].visibility;
					if (!(v >= 0 && v <= 1 && result[k].z == (scene == REJECT ? 8 : 6))) bad++;
					sum += v;
					double diff = fabs(v-last[k].visibility);
					change += diff;
					peak = fmax(peak,diff);
					count++;
				}
			}
			memcpy(last,result,sizeof(last));
			if (frame+1<end) cb = [queue commandBuffer];
		}
		double mean=sum/count;
		if (bad) check("invalid visibility or depth",NO,bad);
		switch (scene) {
			case PLANE: check("open plane",mean>.995,mean); break;
			case WALL: wall=mean; check("one-block wall",mean>.35 && mean<.995,mean); break;
			case LIMIT:
				// A panel 1.51 blocks away is still inside the 1.75 sphere. Its solid angle must shrink relative
				// to the nearer panel.
				check("smaller distant disk",mean>wall && mean<1,mean);
				break;
			case CORNER:
				check("inside corner",mean<.94 && mean>.35,mean);
				check("still mean absolute frame delta",change/count<.035 && peak<.16,change/count);
				break;
			case REPROJECT: check("translated history",mean<.96,mean); break;
			case REJECT: check("depth rejection",mean>.995,mean); break;
		}
	}
}

// A one-block step across the old cutoff. Split horizontally through its crease, including
// an overlapping, closer LOD behind vanilla coverage. The composite always gives vanilla priority.
static double dhStep(Targets *t, Method *m, float z, BOOL split) {
	float *world = t->upload.contents;
	static float lod[H][W];
	for (int y=0; y<H; y++) for (int x=0; x<W; x++) {
		float surface = x < W/2 ? z : z-1;
		BOOL far = split && y >= H/2;
		world[y*W+x] = far ? 0 : .05f/surface;
		lod[y][x] = far ? surface : z-10;
	}
	uploadDepth(t);
	[t->dh replaceRegion:MTLRegionMake2D(0,0,W,H) mipmapLevel:0 withBytes:lod bytesPerRow:W*4];
	// Keep the same projected footprint when testing the fade.
	float sx = W/(12*z), sy = H/(12*z);
	AoParams a = {
		.inverse = {sx,0,0,0, 0,sy,0,0, 0,0,0,20, 0,0,1,0},
		.previous = {1/sx,0,0,0, 0,1/sy,0,0, 0,0,0,1, 0,0,.05,0},
		.size = {W,H,0,0}
	};
	Command cb = [queue commandBuffer];
	Texture out = nil;
	for (int f=0; f<32; f++) out = draw(cb,t,m,a,f);
	complete(cb);
	readback(out);
	double mean=0;
	for (int y=H/4; y<H/2; y++) mean += result[y*W/2+W/4-1].visibility;
	return mean/(H/4);
}

static void dhGate(Targets *t) {
	Method m = buildMethod("DH",1,32,0,NO,NO,YES);
	t->dh = texture(W,H,MTLPixelFormatR32Float,1,YES);
	dhStep(t,&m,128,NO);
	memcpy(last,result,sizeof(last));
	double v = dhStep(t,&m,128,YES), delta=0;
	int bad=0;
	for (int i=0; i<N; i++) {
		if (result[i].z != last[i].z || result[i].z != (i%(W/2) < W/4 ? 128 : 127)) bad++;
		delta = fmax(delta,fabs(result[i].visibility-last[i].visibility));
	}
	check("DH opaque ownership",bad==0,bad);
	check("DH split vs continuous max delta",delta<.001,delta);
	check("DH crease at 128",v>.1 && v<.98,v);
	double mid = dhStep(t,&m,184,YES);
	check("DH half fade at 184",fabs(mid-(1+v)/2)<.025,mid);
	double end = dhStep(t,&m,224,YES);
	check("DH fade end at 224",end==1,end);
	t->dh = nil;
}

// contact.metal against rays traced through the same boxes. The light comes from behind the block, over the ground in front.
// A leaf turned 45 degrees with the light behind it must not shade itself: its packed normal is 4 degrees off (contact.metal).
static void backlitGate(void) {
	enum { BW = 960, BH = 508 };
	NSError *error = nil;
	NSString *text = [[source(@"ao.metal") stringByAppendingString:source(@"cortao.metal")] stringByAppendingString:source(@"contact.metal")];
	id<MTLLibrary> lib = [dev newLibraryWithSource:text options:nil error:&error];
	id<MTLComputePipelineState> march = lib ? [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"contact_march"] error:&error] : nil;
	if (!march) { NSLog(@"FAIL AO contact backlit %@",error); exit(1); }
	Targets t = targets(2*BW,2*BH,YES);
	Method m = buildMethod("backlit",1,32,0,NO,NO,NO);
	Texture raw = texture(BW,BH,MTLPixelFormatR8Unorm,1,YES);
	unsigned char *lit = malloc(BW*BH);
	float *world = t.upload.contents, sy = (float)BH/BW;
	int dark = 0, seen = 0;
	for (int k=0; k<12; k++) {
		// One infinite plane through (0,0,2), 45 degrees to the axes, with nothing else to cast a shadow.
		float turn = k%2 ? M_PI/4 : -M_PI/4, tilt = .1f*(k/2);
		V n = {sinf(turn),0,-cosf(turn)}, l = simd_normalize((V){-n.x + tilt,.4f + .1f*tilt,-n.z});
		struct { AoParams a; float light[4]; } p = {{.inverse = {1,0,0,0, 0,sy,0,0, 0,0,0,20, 0,0,1,0}, .previous = {1,0,0,0, 0,1,0,0, 0,0,0,1, 0,0,1,0}, .size = {2*BW,2*BH,0,0}}, {l.x,l.y,l.z,0}};
		for (int y=0; y<2*BH; y++) for (int x=0; x<2*BW; x++) {
			V ray = {(2.f*x+1-2*BW)/(2*BW),(2.f*y+1-2*BH)/(2*BW),1};
			float z = simd_dot(n,(V){0,0,2})/simd_dot(n,ray);
			world[y*2*BW+x] = z > 0 && z < 40 ? .05f/z : 0;
		}
		uploadDepth(&t);
		Command cb = [queue commandBuffer];
		draw(cb,&t,&m,p.a,0);
		id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
		[e setComputePipelineState:march];
		[e setBytes:&p length:sizeof(p) atIndex:0];
		[e setTexture:t.surface atIndex:0];
		[e setTexture:raw atIndex:1];
		[e dispatchThreads:MTLSizeMake(BW,BH,1) threadsPerThreadgroup:MTLSizeMake(8,8,1)];
		[e endEncoding];
		complete(cb);
		[raw getBytes:lit bytesPerRow:BW fromRegion:MTLRegionMake2D(0,0,BW,BH) mipmapLevel:0];
		for (int i=0; i<BW*BH; i++) { dark += lit[i] < 250; seen++; }
	}
	check("contact backlit leaf does not shade itself",dark<.001*seen,(double)dark/seen);
	free(lit);
}

static void contactGate(Targets *t) {
	NSError *error = nil;
	NSString *text = [[source(@"ao.metal") stringByAppendingString:source(@"cortao.metal")] stringByAppendingString:source(@"contact.metal")];
	id<MTLLibrary> lib = [dev newLibraryWithSource:text options:nil error:&error];
	if (!lib) { NSLog(@"FAIL AO contact compile %@",error); exit(1); }
	id<MTLComputePipelineState> march = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"contact_march"] error:&error];
	id<MTLComputePipelineState> filter = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"contact_filter"] error:&error];
	if (!march || !filter) { NSLog(@"FAIL AO contact pipeline %@",error); exit(1); }
	Method m = buildMethod("contact",1,32,0,NO,NO,NO);
	Texture raw = texture(W/2,H/2,MTLPixelFormatR8Unorm,1,YES), out = texture(W/2,H/2,MTLPixelFormatR8Unorm,1,YES);
	static unsigned char lit[N];
	V l = simd_normalize((V){.2f,.5f,.84f});
	for (int scene=PLANE; scene<=GRAZE; scene+=GRAZE-PLANE) {
		struct { AoParams a; float light[4]; } p = {prepare(t,scene,NO), {l.x,l.y,scene==PLANE ? -l.z : l.z,0}};
		// The block's foot through a long lens: a texel is about a hundredth of a block, as a few blocks away in the game.
		Scene s = makeScene(scene);
		float k = .12f, sy = (float)H/W, pitch = atanf(1.62f/6.7f), c = cosf(pitch), sn = sinf(pitch);
		if (scene != PLANE) {
			AoParams near = {.inverse = {k,0,0,0, 0,c*sy*k,sn*sy*k,0, 0,0,0,20, 0,-sn,c,0}, .previous = {1,0,0,0, 0,1,0,0, 0,0,0,1, 0,0,1,0}, .size = {W,H,0,0}};
			p.a = near;
			float *world = t->upload.contents;
			for (int y=0; y<H; y++) for (int x=0; x<W; x++) {
				V ray = (V){k*(2*x+1-W)/W,0,0} + (V){0,-sn,c} + (V){0,c,sn} * (k*(2*y+1-H)/W);
				float d = INFINITY;
				for (int j=0; j<s.count; j++) d = fminf(d,intersect(s.boxes[j],(V){0,0,0},1.f/ray,NULL));
				world[y*W+x] = .05f/d;
			}
			uploadDepth(t);
		}
		Command cb = [queue commandBuffer];
		draw(cb,t,&m,p.a,0); // its prepass writes the surfaces
		id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
		[e setComputePipelineState:march];
		[e setBytes:&p length:sizeof(p) atIndex:0];
		[e setTexture:t->surface atIndex:0];
		[e setTexture:raw atIndex:1];
		[e dispatchThreads:MTLSizeMake(W/2,H/2,1) threadsPerThreadgroup:MTLSizeMake(8,8,1)];
		[e setComputePipelineState:filter];
		[e setTexture:out atIndex:2];
		[e dispatchThreads:MTLSizeMake(W/2,H/2,1) threadsPerThreadgroup:MTLSizeMake(8,8,1)];
		[e endEncoding];
		complete(cb);
		[out getBytes:lit bytesPerRow:W/2 fromRegion:MTLRegionMake2D(0,0,W/2,H/2) mipmapLevel:0];
		if (scene==PLANE) {
			int dark=0;
			for (int i=0; i<N; i++) dark += lit[i] != 255;
			check("contact open plane stays lit",dark==0,dark);
			continue;
		}
		double errorIn=0, errorOut=0;
		int in=0, away=0;
		for (int y=0; y<H/2; y++) for (int x=0; x<W/2; x++) {
			V ray = (V){k*(4*x+3-W)/W,0,0} + (V){0,-sn,c} + (V){0,c,sn} * (k*(4*y+3-H)/W);
			if (ray.y >= 0) continue;
			V q = ray * (-1.62f/ray.y); // on the ground, in front of the block
			if (q.z >= 6.98f || q.z < 3) continue;
			V origin = q + (V){0,.0001f,0};
			float hit = intersect(s.boxes[1],origin,1.f/l,NULL), u = simd_clamp((hit/.6f-.12f)/.88f,0.f,1.f);
			double d = fabs(lit[y*W/2+x]/255.-(hit > .6f ? 1 : u*u*(3-2*u)));
			if (hit > .6f) { errorOut += d; away++; } else { errorIn += d; in++; }
		}
		printf("contact ground texels %d in the shadow, %d outside\n",in,away);
		check("contact shadow against traced rays",in>200 && errorIn/in<.06,errorIn/in);
		check("contact outside the shadow",errorOut/away<.004,errorOut/away);
	}
}

// Leaves a pixel's width thin, a block away at the game's resolution, against the same march at a quarter of a texel.
static void bladeGate(void) {
	enum { BW = 1920, BH = 1018 };
	Targets t = targets(2*BW,2*BH,YES);
	Scene s = {0};
	add(&s, (V){-100,-3,-10}, (V){100,-.9f,100});
	for (int i=0; i<8; i++) {
		float x = -.9f + i*.25f, z = .75f + .17f*((i*5)%8), h = -.9f + .3f + .06f*((i*3)%8);
		if (i&1) add(&s, (V){x,-.9f,z}, (V){x+.0625f,h,z+.001f}); else add(&s, (V){x,-.9f,z}, (V){x+.001f,h,z+.0625f});
	}
	float pitch = .6f, c = cosf(pitch), sn = sinf(pitch), k = 1.1f, sy = (float)BH/BW;
	V l = simd_normalize((V){.55f,.6f,.45f});
	struct { AoParams a; float light[4]; } p = {{.inverse = {k,0,0,0, 0,c*sy*k,sn*sy*k,0, 0,0,0,20, 0,-sn,c,0}, .previous = {1,0,0,0, 0,1,0,0, 0,0,0,1, 0,0,1,0}, .size = {2*BW,2*BH,0,0}}, {l.x,l.y,l.z,0}};
	float *world = t.upload.contents;
	dispatch_apply(2*BH, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0), ^(size_t y) {
		for (int x=0; x<2*BW; x++) {
			V ray = (V){k*(2*x+1-2*BW)/(2*BW),0,0} + (V){0,-sn,c} + (V){0,c,sn} * (k*(2.f*y+1-2*BH)/(2*BW));
			float d = INFINITY;
			for (int j=0; j<s.count; j++) d = fminf(d,intersect(s.boxes[j],(V){0,0,0},1.f/ray,NULL));
			world[y*2*BW+x] = isinf(d) ? 0 : .05f/d;
		}
	});
	uploadDepth(&t);
	Method m = buildMethod("blades",1,32,0,NO,NO,NO);
	NSString *text = [[source(@"ao.metal") stringByAppendingString:source(@"cortao.metal")] stringByAppendingString:source(@"contact.metal")];
	Texture raw = texture(BW,BH,MTLPixelFormatR8Unorm,1,YES), out = texture(BW,BH,MTLPixelFormatR8Unorm,1,YES);
	unsigned char *image[2] = {malloc(BW*BH), malloc(BW*BH)};
	for (int dense=0; dense<2; dense++) {
		NSError *error = nil;
		MTLCompileOptions *options = [MTLCompileOptions new];
		if (dense) options.preprocessorMacros = @{@"CONTACT_DENSE": @1};
		id<MTLLibrary> lib = [dev newLibraryWithSource:text options:options error:&error];
		id<MTLComputePipelineState> march = lib ? [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"contact_march"] error:&error] : nil;
		id<MTLComputePipelineState> filter = lib ? [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"contact_filter"] error:&error] : nil;
		if (!march || !filter) { NSLog(@"FAIL AO contact blades %@",error); exit(1); }
		double best = 1e9;
		for (int run=0; run<(dense ? 1 : 8); run++) {
			Command cb = [queue commandBuffer];
			draw(cb,&t,&m,p.a,0);
			complete(cb);
			cb = [queue commandBuffer];
			id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
			[e setComputePipelineState:march];
			[e setBytes:&p length:sizeof(p) atIndex:0];
			[e setTexture:t.surface atIndex:0];
			[e setTexture:raw atIndex:1];
			[e dispatchThreads:MTLSizeMake(BW,BH,1) threadsPerThreadgroup:MTLSizeMake(8,8,1)];
			[e setComputePipelineState:filter];
			[e setTexture:out atIndex:2];
			[e dispatchThreads:MTLSizeMake(BW,BH,1) threadsPerThreadgroup:MTLSizeMake(8,8,1)];
			[e endEncoding];
			complete(cb);
			best = fmin(best,cb.GPUEndTime-cb.GPUStartTime);
		}
		if (!dense) printf("contact blades %.3f ms\n",best*1e3);
		[out getBytes:image[dense] bytesPerRow:BW fromRegion:MTLRegionMake2D(0,0,BW,BH) mipmapLevel:0];
		const char *dump = getenv("AOCHECK_DUMP");
		if (dump) {
			FILE *f = fopen([NSString stringWithFormat:@"%s-%d.pgm",dump,dense].UTF8String,"wb");
			if (f) { fprintf(f,"P5 %d %d 255\n",BW,BH); fwrite(image[dense],1,BW*BH,f); fclose(f); }
		}
	}
	int shadow=0, wrong=0;
	for (int i=0; i<BW*BH; i++) {
		if (image[1][i] < 230) shadow++;
		if (abs(image[0][i]-image[1][i]) > 40) wrong++;
	}
	check("contact thin blades shadow texels",shadow>5000,shadow);
	check("contact thin blades against a dense march",wrong<.05*shadow,(double)wrong/shadow);
	free(image[0]); free(image[1]);
}

static void compareScene(Targets *t, int scene, Method *methods, int count) {
	AoParams a = prepare(t,scene,YES);
	for (int k=0; k<count; k++) @autoreleasepool {
		Method *m = &methods[k];
		printf("%-10s %-20s", names[scene],m->label);
		Command cb = [queue commandBuffer];
		for (int f=0; f<FRAMES; f++) {
			Texture tex = draw(cb,t,m,a,f);
			if (f!=0 && f!=3 && f!=FRAMES-1) continue;
			complete(cb);
			readback(tex);
			double err=0,bias=0,reference=0,edge=0;
			int n=0;
			for (int i=0; i<N; i++) {
				float v = result[i].visibility;
				if (!(v >= 0 && v <= 1)) { check("visibility range",NO,v); return; }
				if (truth[scene][i] < 0) continue;
				float d = v-truth[scene][i];
				err += fabs(d);
				bias += d;
				reference += truth[scene][i];
				n++;
			}
			if (!n) { check("empty scene",NO,n); return; }
			printf("  %.6f %+.6f",err/n,bias/n);
			if (f==FRAMES-1) {
				m->error += err/n/SCENES;
				m->bias += bias/n/SCENES;
				printf("   ref=%.5f n=%d",reference/n,n);
				if (scene==CORNER) {
					for (int y=24; y<H/2-24; y++) edge+=result[y*W/2+X/2-1].visibility;
					printf(" edge=%.4f/%.4f",edge/(H/2-48),truth[scene][H/4*W/2+X/2-1]);
				}
			} else cb = [queue commandBuffer];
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
	AoParams a = prepare(&t,STAIRS,NO);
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
	printf("AO 1024x576 stairs, median GPU ms (7 x 32), scene-mean MAE and signed bias at frame 64\n");
	for (int i=0; i<count; i++) {
		Method *m=&methods[i];
		qsort(m->times,7,sizeof(double),ascending);
		printf("%-20s %.5f ms [%.5f,%.5f]  %.6f %+.6f\n",m->label,m->times[3],m->times[0],m->times[6],m->error,m->bias);
	}
}

int main(int argc, const char **argv) {
	@autoreleasepool {
		BOOL compare = argc>=3 && !strcmp(argv[2],"compare");
		BOOL sweep = argc==4 && !strcmp(argv[3],"sweep");
		if (argc<2 || argc>4 || (argc>2 && !compare) || (argc>3 && !sweep)) return 2;
		dev = MTLCreateSystemDefaultDevice();
		queue = [dev newCommandQueue];
		if (!queue) { fprintf(stderr,"FAIL AO needs Metal\n"); return 1; }
		root = @(argv[1]);
		printf("AO on %s\n",dev.name.UTF8String);
		Method methods[16] = {0};
		int count=0;
		methods[count++] = method("CORTAO-L",0,32,0,NO,NO);
		methods[count++] = method("CORTAO-N",1,32,0,NO,NO);
		methods[count++] = method("CORTAO-H",2,32,0,NO,NO);
		if (sweep) {
			methods[count++] = method("lut4x32",1,32,4,NO,NO);
			methods[count++] = method("lut6x8",1,8,6,NO,NO);
			methods[count++] = method("lut6x16",1,16,6,NO,NO);
			methods[count++] = method("lut6x32",1,32,6,NO,NO);
			methods[count++] = method("lut8x32",1,32,8,NO,NO);
			methods[count++] = method("lut16x32",2,32,16,NO,NO);
			methods[count++] = method("analytic6x8",1,8,6,YES,NO);
			methods[count++] = method("analytic6x16",1,16,6,YES,NO);
			methods[count++] = method("analytic6x32",1,32,6,YES,NO);
			methods[count++] = method("filtered6x32",1,32,6,NO,YES);
		}
		Targets t=targets(W,H,YES);
		if (!compare) {
			for (int i=0; i<count; i++) gate(&t,&methods[i]);
			dhGate(&t);
			contactGate(&t);
			bladeGate();
			backlitGate();
		} else {
			printf("AO %d cosine rays, radius 1.75. Columns MAE bias at frames 1, 4, %d. Positive means too bright.\n",RAYS,FRAMES);
			for (int scene=0; scene<SCENES; scene++) compareScene(&t,scene,methods,count);
			timings(methods,count);
		}
		return failures ? 1 : 0;
	}
}
