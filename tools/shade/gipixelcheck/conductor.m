// Copyright 2026 mcopt-shade contributors. Apache-2.0.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <math.h>
#include <simd/simd.h>

// The integral uses uniform azimuth and equal probability rings of the ordinary
// GGX normal distribution. Production samples visible normals and never uses
// this quadrature or its Jacobian.
static double referenceEnergy(double nv, double alpha, double f0) {
	const unsigned rings = 512, slices = 512;
	double sum = 0, vx = sqrt(1 - nv * nv), a2 = alpha * alpha;
	for (unsigned i = 0; i < rings; i++) {
		double u = (i + .5) / rings, nh = sqrt((1 - u) / (1 + (a2 - 1) * u)), sh = sqrt(1 - nh * nh);
		for (unsigned j = 0; j < slices; j++) {
			double vh = vx * sh * cos(2 * M_PI * (j + .5) / slices) + nv * nh, nl = 2 * vh * nh - nv;
			if (nl <= 0 || vh <= 0)
				continue;
			double g = 2 * nv * nl / (nl * sqrt(a2 + (1 - a2) * nv * nv) + nv * sqrt(a2 + (1 - a2) * nl * nl));
			sum += (f0 + (1 - f0) * pow(1 - vh, 5)) * g * vh / (nv * nh);
		}
	}
	return sum / (rings * slices);
}
static void require(BOOL value, NSString *msg) {
	if (!value) {
		fflush(stdout); // the lines before it come first in a log file too
		fprintf(stderr, "FAIL %s\n", msg.UTF8String);
		exit(1);
	}
}
int main(int argc, char **argv) {
	@autoreleasepool {
		require(argc == 2, @"expected shader directory");
		NSString *dir = @(argv[1]);
		NSString *source =
			[NSString stringWithContentsOfFile:[dir stringByAppendingPathComponent:@"ptgi_conductor.metal"]
									  encoding:NSUTF8StringEncoding
										 error:NULL];
		require(source != nil, @"read conductor shader");
		NSString *kernel =
			@
		"kernel void testConductor(device float4 *result [[buffer(0)]], uint gid [[thread_position_in_grid]]) {\n"
			 "  uint i=gid&16383, k=gid>>14; const float a[4]={.01,.16,.64,1.}, z[3]={1.,.5,.1};\n"
			 "  float alpha=a[k/3], nv=z[k%3]; float3 n=float3(0,0,1),v=float3(sqrt(1-nv*nv),0,nv);\n"
			 "  float2 u=float2((float(i)+.5)/16384.,(float(reverse_bits(i))+.5)*2.3283064365386963e-10);\n"
			 "  float3 l=giConductorSample(n,v,alpha,u), f=float3(.65); float p=0,reversePdf=0;\n"
			 "  float3 response=giConductorResponse(n,v,l,f,alpha,p);\n"
			 "  float r=giConductorResponse(n,l,v,f,alpha,reversePdf).x, nl=dot(n,l);\n"
			 "  float energy=p>0?response.x*max(0.,nl)/(M_PI_F*p):0.;\n"
			 "  result[gid]=float4(energy,p,abs(response.x-r)/max(1.,response.x),nl); }";
		id<MTLDevice> d = MTLCreateSystemDefaultDevice();
		require(d != nil, @"no Metal device");
		NSError *error = nil;
		NSString *program =
			[NSString stringWithFormat:@"#include <metal_stdlib>\nusing namespace metal;\n%@\n%@", source, kernel];
		id<MTLLibrary> lib = [d newLibraryWithSource:program options:nil error:&error];
		require(lib != nil, error.description);
		id<MTLComputePipelineState> pipe =
			[d newComputePipelineStateWithFunction:[lib newFunctionWithName:@"testConductor"] error:&error];
		require(pipe != nil, error.description);
		const uint count = 16384 * 12;
		id<MTLBuffer> out = [d newBufferWithLength:count * sizeof(simd_float4) options:MTLResourceStorageModeShared];
		id<MTLCommandQueue> q = [d newCommandQueue];
		id<MTLCommandBuffer> cb = [q commandBuffer];
		id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
		[enc setComputePipelineState:pipe];
		[enc setBuffer:out offset:0 atIndex:0];
		[enc dispatchThreads:MTLSizeMake(count, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
		[enc endEncoding];
		[cb commit];
		[cb waitUntilCompleted];
		require(cb.status == MTLCommandBufferStatusCompleted, cb.error.description);
		const double rough[] = {.01, .16, .64, 1.}, cosine[] = {1., .5, .1};
		for (int k = 0; k < 12; k++) {
			double energy = 0, err = 0;
			for (int i = 0; i < 16384; i++) {
				simd_float4 sample = ((simd_float4 *)out.contents)[k * 16384 + i];
				require(isfinite(sample.x) && sample.x >= 0 && sample.y >= 0, @"finite nonnegative GGX path weights");
				energy += sample.x / 16384.;
				err = fmax(err, sample.z);
			}
			double ref = referenceEnergy(cosine[k % 3], rough[k / 3], .65);
			printf("CONDUCTOR GGX alpha=%.2f NoV=%.1f sampled=%.7f quadrature=%.7f reciprocal_error=%.7g\n",
				   rough[k / 3], cosine[k % 3], energy, ref, err);
			require(fabs(energy - ref) < .003 && energy <= 1 && err < .001,
					@"visible-normal GGX energy, reciprocity or viewing-angle limit");
		}
		puts("PASS conductor BSDF sampling, authored Fresnel reflectance and reciprocity");
	}
}
