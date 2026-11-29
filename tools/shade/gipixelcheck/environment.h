// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// A high-frequency transmission field exercises the 256 × 128 cloud-dome footprint.
// Integrate the analytic field densely in each octahedral cell, independently of the shader.
static double stripedCloudTransmission(double u, double v) {
	return .55 + .40 * cos(2 * M_PI * (23 * u + 11 * v));
}

static void checkCloudFootprint(GiPixel *s, Enc *enc, GiPixelParams p) {
	MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float
	                                                                              width:256 height:128 mipmapped:NO];
	td.storageMode = MTLStorageModeShared;
	td.usage = MTLTextureUsageShaderRead;
	[testCloudDome release];
	testCloudDome = [enc->ctx->device newTextureWithDescriptor:td];
	_Float16 *values = calloc(256 * 128 * 4, sizeof(*values));
	for (int y = 0; y < 128; y++)
		for (int x = 0; x < 256; x++)
			values[4 * (y * 256 + x) + 3] = stripedCloudTransmission((x + .5) / 256, (y + .5) / 128);
	[testCloudDome replaceRegion:MTLRegionMake2D(0,0,256,128) mipmapLevel:0 withBytes:values bytesPerRow:256*8];
	for (int i = 0; i < 128 * 80 * 4; i++) values[i] = 1;
	[testAtmosphere replaceRegion:MTLRegionMake2D(0,0,128,80) mipmapLevel:0 withBytes:values bytesPerRow:128*8];
	free(values);
	p.sky = (simd_float4){1,1,1,0};
	p.environment = (simd_float4){1,0,1,1};
	id<MTLComputeCommandEncoder> e = [mc_frame_cmd(enc) computeCommandEncoder];
	check(giPrepareEnvironment(s,e,&p), "prepare cloud footprint");
	[e endEncoding];
	float *observed = pixels(enc,s->environment);
	double sumSq = 0, sum = 0, weight = 0;
	for (int y = 0; y < 32; y++) for (int x = 0; x < 32; x++) {
		double light = 0, area = 0;
		for (int sy = 0; sy < 16; sy++) for (int sx = 0; sx < 16; sx++) {
			double u = (x + (sx + .5) / 16) / 32, v = (y + (sy + .5) / 16) / 32;
			double dx = u + v - 1, dz = u - v, dy = 1 - fabs(dx) - fabs(dz);
			double inv = 1 / sqrt(dx*dx + dy*dy + dz*dz), w = inv * inv * inv;
			double z = fmin(1., dy * inv / .02), fade = z * z * (3 - 2 * z);
			double transmission = stripedCloudTransmission(atan2(dz,dx) / (2 * M_PI), sqrt(dy * inv));
			light += w * (1 + fade * (transmission - 1));
			area += w;
		}
		double expected = light / area, error = observed[4 * (y * 32 + x)] - expected;
		sumSq += error * error * area;
		sum += light;
		weight += area;
	}
	free(observed);
	double relativeError = sqrt(sumSq / weight) / (sum / weight);
	printf("SKY_CLOUD_FOOTPRINT relative_error=%.6f\n", relativeError);
	check(relativeError < .10, "diffuse sky integrates sub-texel cloud transmission over solid angle");

	// A new frame can remove the dome or switch dimensions without retaining its old cloud field.
	p.sky = (simd_float4){.25,.5,.75,0};
	p.environment.z = 0;
	e = [mc_frame_cmd(enc) computeCommandEncoder];
	check(giPrepareEnvironment(s,e,&p), "prepare the next clear sky");
	[e endEncoding];
	observed = pixels(enc,s->environment);
	for (int i = 0; i < 32 * 32; i++)
		for (int j = 0; j < 3; j++) check(observed[4*i+j] == p.sky[j], "cloud toggle and new sky tint apply immediately");
	free(observed);
	p.environment.w = 0;
	check(!giPrepareEnvironment(s,nil,&p), "skip directional sky outside its dimension");
}

// The synthetic sky has radiance 1 + k * dot(d, horizontalSun) in each channel.
// Its upward irradiance/pi is exactly 1. A white vertical wall facing the sun
// integrates to 1/2 + k/3 over the upper hemisphere; the opposing wall sees 1/2 - k/3.
static void directionalSkyTest(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth,
                               GiPixelParams p, GiCell *cells, GiParams *gp) {
	int n=gp->info[0];
	memset(cells,0,n*n*n*sizeof(*cells));
	for(int z=0;z<n;z++)for(int y=0;y<n;y++)for(int x=0;x<n;x++) {
		GiCell *c = cells+giIndex(x,y,z,n);
		c->sky[0]=1;
		if(z==6)c->albedo[3]=1;
	}
	publish(g,cells,gp);
	MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:128 height:80 mipmapped:NO];
	td.storageMode=MTLStorageModeShared;td.usage=MTLTextureUsageShaderRead;
	testAtmosphere=[enc->ctx->device newTextureWithDescriptor:td];
	td.width=16;td.height=8;
	testCloudDome=[enc->ctx->device newTextureWithDescriptor:td];
	const double k[3]={.85,0,-.75}, scatter[3]={.1,.03,.02};
	_Float16 *values=malloc(128*80*8);
	for(int y=0;y<80;y++)for(int x=0;x<128;x++){
		double u=x/127.,v=y/79.,along=(1-2*u*u)*sqrt(1-v*v*v*v);
		for(int c=0;c<3;c++)values[4*(x+y*128)+c]=1+k[c]*along;
		values[4*(x+y*128)+3]=1;
	}
	[testAtmosphere replaceRegion:MTLRegionMake2D(0,0,128,80) mipmapLevel:0 withBytes:values bytesPerRow:128*8];
	for(int i=0;i<16*8;i++){
		for(int c=0;c<3;c++)values[4*i+c]=scatter[c];
		values[4*i+3]=.25;
	}
	[testCloudDome replaceRegion:MTLRegionMake2D(0,0,16,8) mipmapLevel:0 withBytes:values bytesPerRow:16*8];
	free(values);
	p.sky=(simd_float4){.4,.3,.28,0};p.sun=(simd_float4){0};
	p.control=(simd_uint4){8,1,723,1};p.settings=(simd_float4){0,1,0,0};
	for(int mode=0;mode<3;mode++){
		float sign=mode==1?-1:1;
		p.environment=(simd_float4){0,sign,mode==2,1};
		double observed[3]={};
		for(int f=0;f<8;f++){
			p.control.z++;
			check(mc_gipixel_resolve(s,g,enc,scene,depth,&p)==1,"directional sky paths");
			for(int c=0;c<3;c++)observed[c]+=readMean(enc,s->raw,c,0)/8;
		}
		for(int c=0;c<3;c++) {
			double expected=.8*p.sky[c]*(.5+sign*k[c]/3);
			if (mode==2) {
				double integral=0;
				for (int j=0;j<4096;j++) {
					double y=(j+.5)/4096, h=sqrt(1-y*y), u=fmin(1.,y/.02);
					double fade=u*u*(3-2*u), transmittance=1-.75*fade;
					integral+=(2*h*(transmittance+scatter[c]*fade)+sign*k[c]*transmittance*M_PI*.5*h*h)/M_PI;
				}
				expected=.8*p.sky[c]*integral/4096;
			}
			printf("SKY_DIRECTION mode=%d channel=%d receiver=%.7f reference=%.7f\n",mode,c,observed[c],expected);
			check(fabs(observed[c]-expected)<.0025+expected*.025,"skyview orientation, energy and cloud transmission match hemispherical integral");
		}
	}
	checkCloudFootprint(s,enc,p);
	[testAtmosphere release];[testCloudDome release];testAtmosphere=testCloudDome=nil;
}
