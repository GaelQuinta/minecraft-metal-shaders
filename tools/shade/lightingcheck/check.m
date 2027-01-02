// Copyright 2026 mcopt-shade contributors. Apache-2.0.
#include "../look_size.h"
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <math.h>
static id<MTLDevice> dev;
static id<MTLCommandQueue> queue;
enum { COUNT=384 };
// sizeof(ShadeFrame) and sizeof(ShadeLook), read from the compiled probe (sizes): written here as constants, the look's went
// stale the first time ShadeLook grew, and every run since stopped at "uniform size".
static int FRAME, LOOK;
static void check(BOOL ok,const char *why){if(!ok){fprintf(stderr,"FAIL %s\n",why);exit(1);}}
static void complete(id<MTLCommandBuffer> cb){[cb commit];[cb waitUntilCompleted];check(cb.status==MTLCommandBufferStatusCompleted,cb.error.description.UTF8String);}
static NSData *readData(NSString *path){NSData *d=[NSData dataWithContentsOfFile:path];check(d!=nil,path.UTF8String);return d;}
static NSString *source(NSString *path){return [[NSString alloc] initWithData:readData(path) encoding:NSUTF8StringEncoding];}
static id<MTLLibrary> library(NSString *folder,NSString *probe,BOOL current){
 NSError *error=nil;MTLCompileOptions *opts=[MTLCompileOptions new];opts.languageVersion=MTLLanguageVersion3_0;
 NSString *probes=source(probe);
 if(current)probes=[@"\n#define LIGHTINGCHECK_CURRENT_CAVES\n" stringByAppendingString:probes];
 id<MTLLibrary> lib=[dev newLibraryWithSource:[source([folder stringByAppendingPathComponent:@"post.metal"]) stringByAppendingString:probes] options:opts error:&error];
 check(lib!=nil,error.description.UTF8String);return lib;
}
static id<MTLComputePipelineState> pipeline(id<MTLLibrary> lib,NSString *name){NSError *error=nil;
 id<MTLComputePipelineState> p=[dev newComputePipelineStateWithFunction:[lib newFunctionWithName:name] error:&error];check(p!=nil,error.description.UTF8String);return p;}
static void sizes(id<MTLLibrary> lib,NSData *packed){NSError *error=nil;MTLComputePipelineReflection *r=nil;
 check([dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"probe"] options:MTLPipelineOptionBindingInfo|MTLPipelineOptionBufferTypeInfo reflection:&r error:&error]!=nil,error.description.UTF8String);
 for(id<MTLBinding> b in r.bindings)if(b.type==MTLBindingTypeBuffer){int n=(int)((id<MTLBufferBinding>)b).bufferDataSize;if(b.index==16)FRAME=n;else if(b.index==17)LOOK=n;}
 check(FRAME>0&&LOOK>0,"ShadeFrame and ShadeLook among the probe's buffers");
 if(packed.length!=FRAME+LOOK+112){fprintf(stderr,"FAIL uniform size: the fixtures pack %lu bytes, the shader's ShadeFrame + ShadeLook + 112 are %d + %d + 112\n",(unsigned long)packed.length,FRAME,LOOK);exit(1);}
}
static id<MTLTexture> noise3dTex;
static double renderWithTexture(id<MTLComputePipelineState> p,NSData *uniforms,id<MTLBuffer> out,int count,id<MTLBuffer> gpu,id<MTLTexture> tex){
 const char *u=uniforms.bytes;check(uniforms.length==FRAME+LOOK+112,"uniform size");
 id<MTLCommandBuffer> cb=[queue commandBuffer];id<MTLComputeCommandEncoder> e=[cb computeCommandEncoder];
 [e setComputePipelineState:p];[e setBuffer:out offset:0 atIndex:0];[e setBytes:u+FRAME+LOOK length:112 atIndex:1];
 [e setBytes:u length:FRAME atIndex:16];[e setBytes:u+FRAME length:LOOK atIndex:17];if(gpu)[e setBuffer:gpu offset:0 atIndex:18];
 if(tex)[e setTexture:tex atIndex:0];
 [e dispatchThreads:MTLSizeMake(count,1,1) threadsPerThreadgroup:MTLSizeMake(128,1,1)];[e endEncoding];complete(cb);
 return (cb.GPUEndTime-cb.GPUStartTime)*1000;
}
static double render(id<MTLComputePipelineState> p,NSData *uniforms,id<MTLBuffer> out,int count,id<MTLBuffer> gpu){
 return renderWithTexture(p,uniforms,out,count,gpu,nil);
}
static float lum(const float *p){return .2126f*p[0]+.7152f*p[1]+.0722f*p[2];}
static void initGpu(id<MTLBuffer> gpu,float ex){memset(gpu.contents,0,512);float *f=gpu.contents;f[44]=f[45]=f[46]=ex;f[47]=log2f(ex);}
static void addBin(id<MTLBuffer> gpu,float l,uint count){int bin=(int)floorf((log2f(fmaxf(l,1e-7))+14)/22*64);bin=MAX(0,MIN(63,bin));((uint32_t *)gpu.contents)[52+bin]+=count;}
static float expose(id<MTLComputePipelineState> p,NSData *u,id<MTLBuffer> gpu){
 id<MTLCommandBuffer> cb=[queue commandBuffer];id<MTLComputeCommandEncoder> e=[cb computeCommandEncoder];[e setComputePipelineState:p];
 [e setBytes:(const char *)u.bytes+FRAME length:LOOK atIndex:17];[e setBuffer:gpu offset:0 atIndex:18];
 [e dispatchThreads:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(1,1,1)];[e endEncoding];complete(cb);
 float value=((float *)gpu.contents)[44];check(isfinite(value)&&value>0,"finite exposure");
 for(int i=0;i<64;i++)check(((uint32_t *)gpu.contents)[52+i]==0,"histogram reset");return value;
}
static double median(NSArray<NSNumber *> *a){NSArray *s=[a sortedArrayUsingSelector:@selector(compare:)];return [s[s.count/2] doubleValue];}
int main(int argc,const char **argv){@autoreleasepool{
 check(argc==4,"fixture folder, probe source, mode");dev=MTLCreateSystemDefaultDevice();check(dev!=nil,"Metal device");queue=[dev newCommandQueue];
 NSString *folder=@(argv[1]),*probe=@(argv[2]);BOOL perf=strcmp(argv[3],"perf")==0;
 id<MTLLibrary> lib=library(folder,probe,YES);sizes(lib,readData([folder stringByAppendingPathComponent:@"outdoor-current.bin"]));
 id<MTLComputePipelineState> p=pipeline(lib,@"probe"),display=pipeline(lib,@"displayProbe"),meter=pipeline(lib,@"shade_exposure");
 NSString *baselineFolder=[folder stringByAppendingPathComponent:@"baseline"];
 BOOL baseline=[[NSFileManager defaultManager] fileExistsAtPath:[baselineFolder stringByAppendingPathComponent:@"post.metal"]];
 id<MTLLibrary> oldlib=baseline?library(baselineFolder,probe,NO):nil;
 id<MTLComputePipelineState> old=baseline?pipeline(oldlib,@"probe"):nil,oldMeter=baseline?pipeline(oldlib,@"shade_exposure"):nil;
 id<MTLBuffer> result=[dev newBufferWithLength:COUNT*16 options:MTLResourceStorageModeShared],gpu=[dev newBufferWithLength:512 options:MTLResourceStorageModeShared];
 check(LOOK==SHADE_LOOK_BYTES,"ShadeLook probe header matches Metal reflection");
 render(pipeline(lib,@"specularProbe"),readData([folder stringByAppendingPathComponent:@"outdoor-current.bin"]),result,COUNT,nil);
 for(int i=0;i<COUNT;i++){
  const float *v=(const float *)result.contents+i*4;
  check(v[0]==0 && v[0]<=v[1] && v[1]<v[2] && v[2]<=v[3] && v[3]==1,"specular visibility increases from closed to open");
 }
 printf("OK %d specular visibility cases, open and closed limits preserved\n",COUNT);
 id<MTLComputePipelineState> end=pipeline(lib,@"endProbe");
 MTLTextureDescriptor *nd=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:1 height:1 mipmapped:NO];
 id<MTLTexture> noiseTex=[dev newTextureWithDescriptor:nd];
 const uint16_t texel[4]={0,0,0,0x3800}; // 0.5 in the noise channel
 [noiseTex replaceRegion:MTLRegionMake2D(0,0,1,1) mipmapLevel:0 withBytes:texel bytesPerRow:8];
 MTLTextureDescriptor *nd3=[MTLTextureDescriptor new];nd3.textureType=MTLTextureType3D;nd3.pixelFormat=MTLPixelFormatRGBA16Float;
 nd3.width=nd3.height=nd3.depth=1;nd3.storageMode=MTLStorageModeShared;nd3.usage=MTLTextureUsageShaderRead;
 noise3dTex=[dev newTextureWithDescriptor:nd3];
 const uint16_t texel3[4]={0x3800,0x3800,0,0x3C00};
 [noise3dTex replaceRegion:MTLRegionMake3D(0,0,0,1,1,1) mipmapLevel:0 slice:0 withBytes:texel3 bytesPerRow:8 bytesPerImage:8];
 float sky[8][4];
 for(int i=0;i<8;i++){
  NSData *u=readData([folder stringByAppendingPathComponent:[NSString stringWithFormat:@"end-%d.bin",i]]);
  renderWithTexture(end,u,result,4,nil,noiseTex);
  for(int ray=0;ray<4;ray++){
   const float *c=(const float *)result.contents+4*ray;
   for(int k=0;k<3;k++)check(isfinite(c[k])&&c[k]>=0,"finite nonnegative End radiance");
   check(c[3]==(i==0?0:0.5f),"entity rim in its own lane");
   sky[i][ray]=lum(c);
  }
 }
 for(int hole=0;hole<=4;hole+=4){
  for(int ray=0;ray<2;ray++)check(sky[hole+1][ray]>sky[hole][ray],"both galaxies brighten their centres");
  for(int g=0;g<2;g++)check(fabsf(sky[hole+g+2][2]-sky[hole+g][2])>.001f,"void composed in front of both skies");
 }
 check(fabsf(sky[4][3]-sky[0][3])>.001f,"existing black hole still replaces the eclipse");
 printf("OK 8 combinations of End galaxies, void and black hole across 4 directions\n");
 id<MTLComputePipelineState> lava=pipeline(lib,@"lavaProbe");
 for(int noise=0;noise<=1;noise++){
  render(lava,readData([folder stringByAppendingPathComponent:[NSString stringWithFormat:@"lava-%d.bin",noise]]),result,COUNT,nil);
  const float *diff=result.contents; float peak=0;
  for(int i=0;i<COUNT;i++){
   check(diff[i*4+3]==1.75f,"black hole disk survives material controls");
   for(int c=0;c<3;c++){float d=diff[i*4+c]; check(isfinite(d),"finite lava"); peak=fmaxf(peak,d);}
  }
  check(noise ? peak>0.1f : peak==0,"lava range is active only with noise");
 }
 printf("OK %d lava samples per setting, exact glow with noise off\n",COUNT);
 NSMutableArray *measurements=[NSMutableArray array];
 NSArray *names=@[@"outdoor",@"interior",@"cave",@"night",@"rain",@"storm",@"nightvision",@"underwater",@"nether",@"end",@"sunset",@"oldlight"];
 for(NSString *name in names){
  NSData *u=readData([folder stringByAppendingPathComponent:[name stringByAppendingString:@"-current.bin"]]);
  NSData *v=readData([folder stringByAppendingPathComponent:[name stringByAppendingString:@"-natural.bin"]]);
  float a[COUNT*4],b[COUNT*4];render(p,u,result,COUNT,nil);memcpy(a,result.contents,sizeof a);render(p,v,result,COUNT,nil);memcpy(b,result.contents,sizeof b);
  for(int i=0;i<COUNT*4;i++)check(isfinite(b[i])&&b[i]>=0,"finite nonnegative lighting");
  if(baseline){
   NSData *bu=readData([baselineFolder stringByAppendingPathComponent:[name stringByAppendingString:@"-current.bin"]]);
   check([u isEqualToData:bu],"Current uniforms match previous jar");render(old,bu,result,COUNT,nil);
   float maxError=0, maxRelative=0;float *previous=result.contents;
   for(int i=0;i<COUNT*4;i++){maxError=fmaxf(maxError,fabsf(a[i]-previous[i]));maxRelative=fmaxf(maxRelative,fabsf(a[i]-previous[i])/fmaxf(fabsf(previous[i]),.001));}
   printf("Current parity %s: max absolute %.8g, relative %.8g\n",name.UTF8String,maxError,maxRelative);
   check(maxRelative<.003,"Current lighting matches previous jar within half precision");
  }
  float weight=((const float *)v.bytes)[(FRAME+1072)/4];
  if(weight==0)check(memcmp(a,b,sizeof a)==0,"excluded scene unchanged");
  else {
   check(lum(b+7*4)<lum(a+7*4),"sheltered surface darkens");
   if(weight==1)check(lum(b+79*4)>lum(a+79*4),"clear-day sunlit surface brightens");
   check(lum(b+79*4)/lum(b+7*4)>lum(a+79*4)/lum(a+7*4),"daylight/interior contrast increases");
   for(int k=0;k<3;k++)check(fabsf((a[48*4+k]-a[k])-(b[48*4+k]-b[k]))<.004,"torch contribution preserved");
  }
  for(int mode=0;mode<2;mode++){
   NSData *s=mode?v:u;float *raw=mode?b:a;
   initGpu(gpu,1);addBin(gpu,lum(raw+7*4),8000);addBin(gpu,lum(raw+79*4),2000);
   float ex=expose(meter,s,gpu);
   if(baseline&&!mode){initGpu(gpu,1);addBin(gpu,lum(raw+7*4),8000);addBin(gpu,lum(raw+79*4),2000);check(ex==expose(oldMeter,s,gpu),"Current GPU exposure matches previous jar");}
   render(display,s,result,COUNT,gpu);float *hdr=result.contents;
   for(int i=0;i<COUNT*4;i++)check(isfinite(hdr[i])&&hdr[i]>=0&&hdr[i]<=4.0001,"HDR within available peak");
   [measurements addObject:@{@"scene":name,@"mode":mode?@"natural":@"current",@"exposure":@(ex),@"raw_indoor":@(lum(raw+7*4)),@"raw_outdoor":@(lum(raw+79*4)),@"hdr_indoor":@(lum(hdr+7*4)),@"hdr_outdoor":@(lum(hdr+79*4)),@"hdr_ratio":@(lum(hdr+79*4)/fmaxf(lum(hdr+7*4),1e-6))}];
  }
 }
	// Same settled cave and histogram at both endpoints, with skylight varied by the light probe.
	NSData *caveOff = readData([folder stringByAppendingPathComponent:@"cave-look-0.bin"]);
	NSData *caveOn = readData([folder stringByAppendingPathComponent:@"cave-look-100.bin"]);
	float caveBefore[COUNT * 4];
	render(p, caveOff, result, COUNT, nil);
	memcpy(caveBefore, result.contents, sizeof caveBefore);
	render(p, caveOn, result, COUNT, nil);
	const float *caveAfter = result.contents;
	check(lum(caveAfter) < lum(caveBefore), "cave floor darkens");
	check(lum(caveAfter + 16 * 4) > lum(caveBefore + 16 * 4), "level-5 torch pool brightens");
	check(lum(caveAfter + 144 * 4) > lum(caveBefore + 144 * 4), "level-5 torch pool brightens on a west wall");
	check(lum(caveAfter + 144 * 4) / lum(caveAfter + 16 * 4) < .75, "lit west cave face still has directional contrast");
	for (int i = 0; i < COUNT; i++)
		if (i % 16 >= 5) check(memcmp(caveAfter + i * 4, caveBefore + i * 4, 4 * sizeof(float)) == 0, "sky-lit surface preserved");
	initGpu(gpu, 1); addBin(gpu, .005, 10000);
	float caveExposure = expose(meter, caveOff, gpu);
	initGpu(gpu, 1); addBin(gpu, .005, 10000);
	check(expose(meter, caveOn, gpu) == caveExposure, "same histogram keeps cave exposure");
	printf("OK cave diffuse, sky-lit surface parity and unchanged GPU exposure bounds\n");
	id<MTLComputePipelineState> glow = pipeline(lib, @"caveGlowProbe");
	float torchAndGlow[20];
	render(glow, caveOn, result, 5, nil);
	memcpy(torchAndGlow, result.contents, sizeof torchAndGlow);
	NSData *torchLow = readData([folder stringByAppendingPathComponent:@"cave-torch-30.bin"]);
	render(glow, torchLow, result, 5, nil);
	const float *torchLowered = result.contents;
	check(lum(torchLowered) < lum(torchAndGlow) * .5f, "torch slider still dims a level-7 torch contribution");
	check(memcmp(torchLowered + 4, torchAndGlow + 4, 3 * sizeof(float)) == 0, "torch slider leaves weak light unchanged");
	check(lum(torchAndGlow + 4) < lum(torchAndGlow) * .5f, "weak level-7 emission stays below torch spill at the same light level");
	check(memcmp(torchLowered + 12, torchAndGlow + 12, 3 * sizeof(float)) == 0, "glow berries are independent at level 14");
	check(lum(torchAndGlow + 12) < lum(torchAndGlow + 16), "berry light stays below the normal level-14 torch pool");
	NSData *glowOff = readData([folder stringByAppendingPathComponent:@"cave-glow-0.bin"]);
	render(glow, glowOff, result, 5, nil);
	const float *glowLowered = result.contents;
	check(memcmp(glowLowered, torchAndGlow, 3 * sizeof(float)) == 0, "weak glow slider leaves torch light unchanged");
	float floorLuma = lum(glowLowered + 8);
	float weakMin = (lum(glowLowered + 4) - floorLuma) / (lum(torchAndGlow + 4) - floorLuma);
	check(fabsf(weakMin - .80f) < .01f, "zero weak glow retains 80 percent of the default weak contribution");
	check(torchAndGlow[3] == .25f && torchAndGlow[7] == 0, "the downward cave ray suppresses aerial blend more strongly");
	render(glow, caveOff, result, 5, nil);
	const float *outside = result.contents;
	check(outside[3] == 1 && outside[7] == 1 && memcmp(outside, outside + 4, 3 * sizeof(float)) == 0, "cave look zero ignores weak attribution and preserves aerial blend");
	printf("OK weak emission and torch slider independence, and downward cave aerial blend\n");
	id<MTLComputePipelineState> sourceProbe = pipeline(lib, @"caveSourceProbe");
	MTLTextureDescriptor *sourceDesc = [MTLTextureDescriptor new];
	sourceDesc.textureType = MTLTextureType3D;
	sourceDesc.pixelFormat = MTLPixelFormatRGBA8Unorm;
	sourceDesc.width = sourceDesc.height = sourceDesc.depth = 4;
	sourceDesc.storageMode = MTLStorageModeShared;
	sourceDesc.usage = MTLTextureUsageShaderRead;
	id<MTLTexture> sourceTexture = [dev newTextureWithDescriptor:sourceDesc];
	check(sourceTexture != nil, "source attribution fixture texture");
	uint8_t voxels[4][4][4][4] = {0};
	for (int z = 0; z < 4; z++) for (int y = 0; y < 4; y++) {
		voxels[z][y][0][3] = 14;
		voxels[z][y][1][3] = 7 << 4;
	}
	[sourceTexture replaceRegion:MTLRegionMake3D(0,0,0,4,4,4) mipmapLevel:0 slice:0 withBytes:voxels bytesPerRow:16 bytesPerImage:64];
	renderWithTexture(sourceProbe, caveOn, result, 13, nil, sourceTexture);
	float sources[52];
	memcpy(sources, result.contents, sizeof sources);
	for (int i = 0; i < 7; i++) {
		float coverage = sources[i * 4 + 3];
		if (i == 1) check(coverage == 1, "isolated weak light uses caveGlow");
		else if (i == 3 || i == 5) check(coverage > 0 && coverage < 1, "partial ordinary light blends into weak spill");
		else check(coverage == 0, "confirmed torch and untracked level 8 use ordinary light");
	}
	check(sources[47] == 1 && sources[51] == 1 && lum(sources + 48) < lum(sources + 44),
		"losing volume confirmation between baked levels 5 and 4 keeps weak light falling");
	check(memcmp(sources, torchAndGlow, 3 * sizeof(float)) == 0
		&& memcmp(sources + 4, torchAndGlow + 4, 3 * sizeof(float)) == 0, "volume attribution reaches diffuse lighting");
	renderWithTexture(sourceProbe, glowOff, result, 11, nil, sourceTexture);
	const float *sourceGlowOff = result.contents;
	check(memcmp(sources, sourceGlowOff, 3 * sizeof(float)) == 0
		&& memcmp(sources + 24, sourceGlowOff + 24, 3 * sizeof(float)) == 0, "weak glow cannot dim a competing torch");
	check(sources[31] == 1 && sources[35] == 0, "adjacent lichen faces exercise different spill attribution");
	for (int i = 7; i <= 9; i++) {
		check(fabsf(lum(sources + i * 4) / lum(sources + 28) - 1) < .01f, "lichen self-light ignores ambiguous or smoothed samples");
		check(fabsf(lum(sourceGlowOff + i * 4) / lum(sourceGlowOff + 28) - 1) < .01f, "lichen matches at zero glow");
	}
	check(lum(sourceGlowOff + 28) > floorLuma && lum(sourceGlowOff + 28) < lum(sources + 28), "lichen remains lit at zero glow");
	check(memcmp(sources + 40, sources + 24, 3 * sizeof(float)) == 0, "strong baked light still lights the lichen");
	renderWithTexture(sourceProbe, torchLow, result, 11, nil, sourceTexture);
	const float *sourceTorchLow = result.contents;
	check(lum(sourceTorchLow) < lum(sources) * .5f && lum(sourceTorchLow + 24) < lum(sources + 24) * .5f,
		"torch slider dims both the mixed pool and its fringe");
	check(memcmp(sourceTorchLow + 28, sources + 28, 3 * sizeof(float)) == 0, "lichen's own light is independent of Torch light");
	printf("OK consistent level-7 lichen surfaces, weak glow minimum and ordinary light above level 7\n");
	id<MTLComputePipelineState> air = pipeline(lib, @"caveAirProbe");
	render(air, caveOn, result, 2, nil);
	const float *airValues = result.contents;
	check(airValues[0] == 0 && airValues[4] == 0 && airValues[5] == 1 && airValues[6] < 1,
		"sealed cave has no aerial blend but long descending rays thin analytic haze");
	NSData *hazeOn = readData([folder stringByAppendingPathComponent:@"cave-opening-haze-on.bin"]);
	NSData *hazeOff = readData([folder stringByAppendingPathComponent:@"cave-opening-haze-off.bin"]);
	render(air, hazeOn, result, 2, nil);
	check(airValues[0] > airValues[4] && airValues[4] > 0, "live aerial haze at a cave opening is weaker down the shaft");
	render(air, hazeOff, result, 2, nil);
	check(airValues[0] == 0 && airValues[4] == 0, "distance haze zero disables the opening's aerial blend");
	printf("OK cave source competition and live distance haze at an opening\n");
 // Compare the complete metering + HDR path across the slider, not just its uniform value.
 NSMutableArray *slider=[NSMutableArray array];float lastRatio=0;
 for(int percent=0;percent<=100;percent+=25){
  NSData *u=readData([folder stringByAppendingPathComponent:[NSString stringWithFormat:@"strength-%d.bin",percent]]);
  render(p,u,result,COUNT,nil);float raw[COUNT*4];memcpy(raw,result.contents,sizeof raw);
  for(int i=0;i<COUNT*4;i++)check(isfinite(raw[i])&&raw[i]>=0,"strong slider cannot produce negative lighting");
  initGpu(gpu,1);addBin(gpu,lum(raw+7*4),8000);addBin(gpu,lum(raw+79*4),2000);float ex=expose(meter,u,gpu);
  render(display,u,result,COUNT,gpu);float *hdr=result.contents;
  for(int i=0;i<COUNT*4;i++)check(isfinite(hdr[i])&&hdr[i]>=0&&hdr[i]<=4.0001,"slider HDR within headroom");
  float ratio=lum(hdr+79*4)/lum(hdr+7*4);check(ratio>lastRatio,"slider contrast increases monotonically");lastRatio=ratio;
  [slider addObject:@{@"percent":@(percent),@"hdr_ratio":@(ratio),@"hdr_indoor":@(lum(hdr+7*4)),@"hdr_outdoor":@(lum(hdr+79*4)),@"exposure":@(ex)}];
  if(percent==50&&baseline){
   NSData *prior=readData([baselineFolder stringByAppendingPathComponent:@"interior-natural.bin"]);
   // A baseline predating Natural has no weight and can only serve as a Current control.
   if(((const float *)prior.bytes)[(FRAME+1072)/4]>0){
    check([u isEqualToData:prior],"50% keeps previous Natural uniforms exactly");
    render(old,prior,result,COUNT,nil);float *previous=result.contents;
    for(int i=0;i<COUNT*4;i++)check(fabsf(raw[i]-previous[i])/fmaxf(fabsf(previous[i]),.001)<.003,"50% retains previous Natural lighting within half precision");
   }
  }
 }
 [[NSJSONSerialization dataWithJSONObject:slider options:NSJSONWritingPrettyPrinted error:nil] writeToFile:[folder stringByAppendingPathComponent:@"strength.json"] atomically:YES];
 printf("OK 0/25/50/75/100%% GPU contrast, positive radiance, HDR bounds and preserved midpoint\n");
 // A tiny sun/emissive patch must not drive exposure; a broad window remains part of the meter.
 for(NSString *name in @[@"interior-current", @"interior-natural", @"strength-100"]){
  NSData *u=readData([folder stringByAppendingPathComponent:[name stringByAppendingString:@".bin"]]);
  initGpu(gpu,1);addBin(gpu,.2,10000);float plain=expose(meter,u,gpu);
  initGpu(gpu,1);addBin(gpu,.2,9900);addBin(gpu,1000,100);float tiny=expose(meter,u,gpu);
  check(fabsf(plain-tiny)<1e-5,"small bright sources excluded from metering");
  initGpu(gpu,1);addBin(gpu,.2,8000);addBin(gpu,8,2000);float window=expose(meter,u,gpu);
  check(window<plain,"broad window participates in metering");
 }
 // GPU adaptation rate from an identical one-EV error toward the target, independent of the CPU reference.
 NSData *natural=readData([folder stringByAppendingPathComponent:@"interior-natural.bin"]);
 NSMutableData *live=[natural mutableCopy];float *l=(float *)((char *)live.mutableBytes+FRAME);l[1008/4+3]=0;
 initGpu(gpu,1);addBin(gpu,.1,8000);addBin(gpu,5,2000);expose(meter,natural,gpu);float target=((float *)gpu.contents)[45];
 initGpu(gpu,target/2);addBin(gpu,.1,8000);addBin(gpu,5,2000);float up=log2f(expose(meter,live,gpu)/(target/2));
 initGpu(gpu,target*2);addBin(gpu,.1,8000);addBin(gpu,5,2000);float down=-log2f(expose(meter,live,gpu)/(target*2));
 check(down>up*4&&up>0,"daylight settles faster than dark adaptation");
 NSData *json=[NSJSONSerialization dataWithJSONObject:measurements options:NSJSONWritingPrettyPrinted error:nil];
 [json writeToFile:[folder stringByAppendingPathComponent:@"contrast.json"] atomically:YES];
 printf("OK %lu scene/mode fixtures x %d surfaces; actual HDR/exposure, torch preservation, guard cases, adaptation%s on %s\n",names.count*2,COUNT,baseline?", previous-jar Current parity":"",dev.name.UTF8String);
 if(perf){
  int count=3840*2160;id<MTLBuffer> large=[dev newBufferWithLength:(NSUInteger)count*16 options:MTLResourceStorageModePrivate];
  NSData *current=readData([folder stringByAppendingPathComponent:@"outdoor-current.bin"]);natural=readData([folder stringByAppendingPathComponent:@"outdoor-natural.bin"]);
  NSData *strong=readData([folder stringByAppendingPathComponent:@"strength-100.bin"]);
  NSMutableArray *samples[4]={[NSMutableArray array],[NSMutableArray array],[NSMutableArray array],[NSMutableArray array]};
  NSMutableString *csv=[NSMutableString stringWithString:@"round,variant,gpu_ms\n"];
  int variants=baseline?4:3;
  for(int round=-6;round<30;round++)for(int j=0;j<variants;j++){
   int k=(round&1)?variants-1-j:j;id<MTLComputePipelineState> state=k==3?old:p;
   double ms=render(state,k==1?natural:k==2?strong:current,large,count,nil);check(isfinite(ms)&&ms>0,"valid GPU timing");
   if(round>=0){[samples[k] addObject:@(ms)];[csv appendFormat:@"%d,%@,%.6f\n",round,(@[@"current",@"natural_50",@"natural_100",@"previous_jar"])[k],ms];}
  }
  [csv writeToFile:[folder stringByAppendingPathComponent:@"performance.csv"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
  NSMutableArray *deltas=[NSMutableArray array];for(int i=0;i<30;i++)[deltas addObject:@([samples[1][i] doubleValue]-[samples[0][i] doubleValue])];
  NSMutableDictionary *report=[@{@"device":dev.name,@"scope":@"3840x2160 production diffuse lighting kernel + float4 store; excludes full game, shadow/texture reads and other passes",@"samples_per_variant":@30,@"current_median_ms":@(median(samples[0])),@"natural_median_ms":@(median(samples[1])),@"paired_delta_median_ms":@(median(deltas))} mutableCopy];
  report[@"natural_100_median_ms"]=@(median(samples[2]));
  NSMutableArray *strongDeltas=[NSMutableArray array];for(int i=0;i<30;i++)[strongDeltas addObject:@([samples[2][i] doubleValue]-[samples[0][i] doubleValue])];
  report[@"natural_100_paired_delta_median_ms"]=@(median(strongDeltas));
  if(baseline)report[@"previous_jar_median_ms"]=@(median(samples[3]));
  [[NSJSONSerialization dataWithJSONObject:report options:NSJSONWritingPrettyPrinted error:nil] writeToFile:[folder stringByAppendingPathComponent:@"performance.json"] atomically:YES];
  printf("4K lighting kernel: Current %.4f ms, Natural 50%% %.4f ms, 100%% %.4f ms; paired delta %+.4f / %+.4f ms GPU\n",median(samples[0]),median(samples[1]),median(samples[2]),median(deltas),median(strongDeltas));
 }
}return 0;}
