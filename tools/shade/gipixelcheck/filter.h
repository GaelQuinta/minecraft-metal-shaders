// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// Two textured, differently lit surfaces share an image edge. Verify that both
// temporal reprojection and the spatial passes respect the original geometry.
static void filterUpload(Enc *e, id<MTLTexture> t, const void *data, size_t bpp) {
	size_t width=t.width, height=t.height, pitch=(width*bpp+255)&~(size_t)255;
	id<MTLBuffer> staging=[e->ctx->device newBufferWithLength:pitch*height options:MTLResourceStorageModeShared];
	for(size_t y=0;y<height;y++)
		memcpy((char *)staging.contents + pitch*y,(const char *)data + width*bpp*y,width*bpp);
	id<MTLBlitCommandEncoder> blit=[mc_frame_cmd(e) blitCommandEncoder];
	[blit copyFromBuffer:staging sourceOffset:0 sourceBytesPerRow:pitch sourceBytesPerImage:pitch*height
	          sourceSize:MTLSizeMake(width,height,1) toTexture:t destinationSlice:0 destinationLevel:0
	   destinationOrigin:MTLOriginMake(0,0,0)];
	[blit endEncoding];
	[staging release];
}
static void filterEdges(GiPixel *s, Enc *e, GiPixelParams params, float z) {
	int w=s->w,h=s->h,count=w*h;
	_Float16 *rgba=calloc(count*4,sizeof(*rgba)),*albedo=calloc(count*4,sizeof(*albedo));
	_Float16 *normals=calloc(count*4,sizeof(*normals)),*motion=calloc(count*2,sizeof(*motion));
	uint8_t *reactive=calloc(count,sizeof(*reactive));
	float *depth=calloc(count,sizeof(*depth));
	params.screen.z=w;params.screen.w=h;
	params.prevViewProj=simd_inverse(params.invViewProj);
	params.movers=(simd_uint4){0};
	for(int i=0;i<count;i++) {
		float tint=(i%w+i/w)&1 ? .25 : .75;
		for(int c=0;c<3;c++) albedo[4*i+c]=tint;
		albedo[4*i+3]=1;
	}
	filterUpload(e,s->diffuse,albedo,8);
	// The first eight frames observe unbiased, alternating 0x and 2x samples. The
	// red wall and blue model translate together by two pixels. Their depths then
	// swap, and the local reactive mask ends all remaining samples on the left.
	for(int frame=0;frame<=11;frame++) {
		int split=w/2+(frame>=8?2:0);
		for(int i=0;i<count;i++) {
			int x=i%w,y=i/w;
			bool left=x<split;
			float shade=frame<8 ? 2*((x+y+frame)&1) : 1;
			float tint=albedo[4*i];
			memset(rgba+4*i,0,8);
			bool green=frame>=9 && !left;
			rgba[4*i+(left?0:green?1:2)] = (frame>=10 && left ? 0 : shade*tint);
			rgba[4*i+3] = frame==11 && left ? 0 : 1;
			normals[4*i+2]=1;
			normals[4*i+3]=left?0:1;
			depth[i]=frame>=9 && !left ? z*1.8f : z;
			motion[2*i]=frame==8?-2:0;
			reactive[i]=frame>=10 && left ? 255 : 0;
		}
		filterUpload(e,s->raw,rgba,8);filterUpload(e,s->normal,normals,8);filterUpload(e,s->depth,depth,4);
		filterUpload(e,s->motion,motion,4);filterUpload(e,s->reactive,reactive,1);
		check(giFilterEncode(s,mc_frame_cmd(e),&params,frame==0),"compute filter dispatch");
		float *result=pixels(e,s->output);
		if (frame>=7) {
			double maxError=0,leak=0;
			for(int y=2;y<h-2;y++) for(int x=3;x<w-3;x++) {
				int i=x+y*w;
				bool left=x<split;
				int color=left?0:frame>=9?1:2;
				for(int c=0;c<3;c++) {
					float expected=(c==color && !(frame>=10 && left))?albedo[4*i+c]:0;
					maxError=fmax(maxError,fabs(result[4*i+c]-expected));
					if(expected==0) leak=fmax(leak,result[4*i+c]);
				}
				if(frame==11 && left) check(result[4*i+3]==0,"invalid receivers clear coverage");
			}
			printf("COMPUTE-FILTER frame=%d max_RGB_error=%.6g cross_surface=%.6g\n",frame,maxError,leak);
			check(maxError<.002 && leak==0,"preserve albedo detail, edited lighting and reprojected silhouettes");
		}
		free(result);
	}
	// Four adjacent surfaces have equal depth and normal. Their class alone must
	// protect history across an edge. Seed a bright frame and inspect the temporal
	// count in the alpha channel before spatial reconstruction can hide rejection.
	for (int i = 0; i < count; i++) {
		unsigned k = (4 * (i % w)) / w;
		for (int c = 0; c < 3; c++) {
			albedo[4 * i + c] = 1;
			normals[4 * i + c] = c == 2 ? 1 : 0;
		}
		albedo[4 * i + 3] = 1;
		normals[4 * i + 3] = k;
		motion[2 * i] = motion[2 * i + 1] = 0;
		reactive[i] = 0;
		depth[i] = z;
	}
	filterUpload(e, s->diffuse, albedo, 8);
	filterUpload(e, s->normal, normals, 8);
	filterUpload(e, s->depth, depth, 4);
	filterUpload(e, s->motion, motion, 4);
	filterUpload(e, s->reactive, reactive, 1);
	for (int frame = 0; frame < 4; frame++) {
		for (int i = 0; i < count; i++) {
			unsigned c = (4 * (i % w)) / w;
			float v = frame == 0 ? 1 : .25;
			rgba[4 * i] = v;
			rgba[4 * i + 1] = 0;
			rgba[4 * i + 2] = 0;
			rgba[4 * i + 3] = !(frame == 2 && c == 3);
			normals[4 * i + 3] = (frame == 2 && c == 2) ? 1 : c;
		}
		filterUpload(e, s->raw, rgba, 8);
		filterUpload(e, s->normal, normals, 8);
		check(giFilterEncode(s, mc_frame_cmd(e), &params, frame == 0), "all four temporal classes");
		float *temporal = pixels(e, s->filter.color[s->filter.read]);
		for (int k = 0; k < 4; k++) {
			int i = ((2 * k + 1) * w / 8) + (h / 2) * w;
			float expected = frame == 0	  ? 1
							 : frame == 1 ? 2
							 : frame == 2 ? (k == 2	  ? 1
											 : k == 3 ? 0
													  : 3)
										  : (k >= 2 ? 1 : 4);
			check(fabsf(temporal[4 * i + 3] - expected) < .0001,
				  "matching class reuses history, changed class and returning invalid start fresh");
		}
		free(temporal);
	}
	printf(
		"COMPUTE-CLASS terrain, entity, far, and plant histories advance; invalid/changed class histories restart\n");
	// A few pixels observe a rare bright path to a small skylight. Integrating
	// the denoised result over each separate planar surface must return all the
	// light that survived temporal reconstruction, including at the image edges.
	for (int i=0; i<count; i++) {
		for (int c=0; c<4; c++) albedo[4*i+c]=1;
		normals[4*i+3]=(i%w>=w/2);
		motion[2*i]=0; reactive[i]=0; depth[i]=z;
	}
	filterUpload(e,s->diffuse,albedo,8); filterUpload(e,s->normal,normals,8);
	filterUpload(e,s->depth,depth,4); filterUpload(e,s->motion,motion,4); filterUpload(e,s->reactive,reactive,1);
	for (int frame=0; frame<40; frame++) {
		for (int i=0; i<count; i++) {
			bool sample=((i*73 + frame*191) % 337)==0;
			rgba[4*i]=sample && i%w<w/2 ? 4 : 0;
			rgba[4*i+1]=0; rgba[4*i+2]=sample && i%w>=w/2 ? 8 : 0;
			rgba[4*i+3]=1;
		}
		filterUpload(e,s->raw,rgba,8);
		check(giFilterEncode(s,mc_frame_cmd(e),&params,frame==0),"sparse irradiance reconstruction");
		if (frame==3 || frame==15 || frame==39) {
			float *temporal=pixels(e,s->filter.color[s->filter.read]),*filtered=pixels(e,s->output);
			double a[2]={},b[2]={};
			for (int i=0; i<count; i++) {
				int side=i%w>=w/2, channel=side*2;
				a[side]+=temporal[4*i+channel]; b[side]+=filtered[4*i+channel];
				check(filtered[4*i+2-channel]==0,"sparse energy stays on the original surface");
			}
			printf("COMPUTE-ENERGY frame=%d red=%.6f blue=%.6f\n",frame,b[0]/a[0],b[1]/a[1]);
			check(fabs(b[0]/a[0]-1)<.003 && fabs(b[1]/a[1]-1)<.003,"spatial reconstruction conserves sparse light");
			free(temporal); free(filtered);
		}
	}
	// Give both walls identical raw rays and identical movement reactivity. Only
	// the left wall sees a source power drop. Its history must respond immediately;
	// the neighboring unchanged light should retain its accumulated samples.
	float previousJitter = 0;
	for (int frame = 0; frame <= 40; frame++) {
		// Alternate the projection by one trace pixel in total. A stationary
		// receiver must reproject by that amount without triggering the motion cap.
		float jitter = frame & 1 ? 1.f / w : -1.f / w;
		params.projection.columns[2].w = -1;
		params.projection.columns[2].x = -jitter;
		params.projection.columns[2].y = 0;
		for (int i = 0; i < count; i++) {
			motion[2*i] = frame ? .5f * (previousJitter - jitter) * w : 0;
			bool powerDrop = frame == 40 && i % w < w / 2;
			albedo[4*i + 3] = powerDrop ? .5 : 1;
			reactive[i] = frame == 40 ? 38 : 0;
			for (int c = 0; c < 3; c++) rgba[4*i + c] = frame == 40 ? .125 : 1;
			rgba[4*i + 3] = 1;
		}
		filterUpload(e, s->raw, rgba, 8);
		filterUpload(e, s->diffuse, albedo, 8);
		filterUpload(e, s->reactive, reactive, 1);
		filterUpload(e, s->motion, motion, 4);
		check(giFilterEncode(s, mc_frame_cmd(e), &params, frame == 0), "receiver-local source power");
		previousJitter = jitter;
	}
	float *powerHistory = pixels(e, s->filter.color[s->filter.read]);
	int fading = 4 * ((h / 2) * w + w / 4);
	int steady = 4 * ((h / 2) * w + 3 * w / 4);
	check(powerHistory[fading + 3] == 1 && fabsf(powerHistory[fading] - .125f) < .001f,
	      "nearby source fading receives the new raw radiance");
	check(powerHistory[steady + 3] > 32 && powerHistory[steady] > .95f,
	      "unchanged source retains its accumulated light");
	printf("COMPUTE-POWER fading_history=%.2f steady_history=%.2f\n",
	       powerHistory[fading + 3], powerHistory[steady + 3]);
	free(powerHistory);

	// Keep the projection fixed and give the same steady wall a genuine two-pixel
	// displacement. The selected history length must now fall to the moving limit.
	for (int i = 0; i < count; i++) motion[2*i] = 2;
	filterUpload(e, s->motion, motion, 4);
	check(giFilterEncode(s, mc_frame_cmd(e), &params, 0), "physical receiver motion");
	float *movingHistory = pixels(e, s->filter.color[s->filter.read]);
	// The existing movement reactivity (38/255) also shortens the 32-sample limit.
	check(movingHistory[steady + 3] <= 32 && movingHistory[steady + 3] > 25,
	      "real motion shortens history while raster jitter alone does not");
	printf("COMPUTE-MOTION moving_history=%.2f\n", movingHistory[steady + 3]);
	free(movingHistory);

	// Both jitter phases stay on the same side of each four-texel shadow stripe.
	for (int i = 0; i < count; i++) {
		for (int c = 0; c < 3; c++) rgba[4*i+c] = ((i % w) & 7) < 4 ? .125 : 1;
		rgba[4*i+3] = albedo[4*i+3] = 1;
		normals[4*i] = normals[4*i+1] = normals[4*i+3] = 0;
		normals[4*i+2] = 1;
		reactive[i] = 0;
		motion[2*i+1] = 0;
	}
	filterUpload(e, s->raw, rgba, 8);
	filterUpload(e, s->normal, normals, 8);
	filterUpload(e, s->diffuse, albedo, 8);
	filterUpload(e, s->reactive, reactive, 1);
	for (int frame = 0; frame < 96; frame++) {
		float jitter = (frame & 1 ? .375f : -.375f) / w;
		params.projection.columns[2].x = -jitter;
		for (int i = 0; i < count; i++) motion[2*i] = frame ? .5f * (previousJitter-jitter) * w : 0;
		filterUpload(e, s->motion, motion, 4);
		check(giFilterEncode(s, mc_frame_cmd(e), &params, frame == 0), "jittered stationary shadow");
		previousJitter = jitter;
	}
	float *shadow = pixels(e, s->filter.color[s->filter.read]);
	double contrast = 0;
	int edges = 0;
	for (int x = 11; x < w-8; x += 8) {
		int at = 4 * (x + w*(h/2));
		contrast += shadow[at+4] - shadow[at];
		edges++;
	}
	free(shadow);
	contrast /= MAX(1, edges);
	printf("COMPUTE-SHADOW-EDGE temporal_contrast=%.5f input_contrast=.87500\n", contrast);
	check(contrast > .80, "stationary subpixel phases preserve a sharp irradiance footprint");
	// A red and a blue light cast adjacent equal-luminance regions on the same wall.
	const float red = 1.f, low = .05f, blue = low + (red-low)*.2126f/.0722f;
	for (int i = 0; i < count; i++) {
		bool redSide = ((i % w) & 7) < 4;
		rgba[4*i] = redSide ? red : low;
		rgba[4*i+1] = low;
		rgba[4*i+2] = redSide ? low : blue;
		for (int c = 0; c < 4; c++) albedo[4*i+c] = 1;
		motion[2*i] = motion[2*i+1] = 0;
	}
	filterUpload(e, s->raw, rgba, 8);
	filterUpload(e, s->diffuse, albedo, 8);
	filterUpload(e, s->motion, motion, 4);
	for (int frame = 0; frame < 80; frame++)
		check(giFilterEncode(s, mc_frame_cmd(e), &params, frame == 0), "equal-luminance color edge");
	float *colored = pixels(e, s->output);
	double redContrast = 0, blueContrast = 0;
	edges = 0;
	for (int x = 11; x < w-8; x += 8) {
		int at = 4 * (x + w*(h/2));
		redContrast += (colored[at] - colored[at+4]) / (red-low);
		blueContrast += (colored[at+6] - colored[at+2]) / (blue-low);
		edges++;
	}
	free(colored);
	printf("COMPUTE-COLOR-EDGE red_fraction=%.5f blue_fraction=%.5f\n", redContrast/edges, blueContrast/edges);
	check(redContrast/edges > .90 && blueContrast/edges > .90, "separate equal-luminance colored illumination");

	free(rgba);free(albedo);free(normals);free(motion);free(reactive);free(depth);
	s->reset=1;
}

// Dark colored texels alternate on one continuous, uniformly lit face. A
// filtered signal leaking out of a bright channel must stay bounded after
// reconstruction with the much darker material guide of its neighbor.
static void checkDarkMaterialEdges(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene,
                                   id<MTLTexture> depth, GiPixelParams p, bool raisedGuide) {
	const simd_float3 colors[] = {{.15,.22,.32},{.009,.004,.002},{.002,.03,.48},
	                              {0,.5,.0005},{.21,0,.31},{.5,.15,0}};
	const simd_float3 incident = {.4,.7,.9};
	const uint16_t code = (5u << 11u) | 2047u;
	unsigned w = (unsigned)scene.width, h = (unsigned)scene.height;
	_Float16 *material = calloc(4*w*h,sizeof(*material));
	_Float16 *albedo = calloc(4*s->w*s->h,sizeof(*albedo));
	_Float16 *reflected = calloc(4*s->w*s->h,sizeof(*reflected));
	for (unsigned y=0; y<h; y++) for (unsigned x=0; x<w; x++) {
		size_t at = 4*(x+w*y);
		simd_float3 color = colors[(x/3 + 3*(y/5)) % 6];
		for (int c=0; c<3; c++) material[at+c] = color[c];
		memcpy(material+at+3,&code,sizeof(code));
	}
	for (unsigned y=0; y<s->h; y++) for (unsigned x=0; x<s->w; x++) {
		unsigned rx = (x+.5)*w/s->w, ry = (y+.5)*h/s->h;
		size_t at = 4*(x+s->w*y);
		for (int c=0; c<3; c++) {
			albedo[at+c] = fmaxf((float)material[4*(rx+w*ry)+c], raisedGuide ? .125f : 0.f);
			reflected[at+c] = (float)albedo[at+c]*incident[c];
		}
		albedo[at+3] = reflected[at+3] = 1;
	}
	filterUpload(enc,s->material,material,8);
	filterUpload(enc,s->raw,reflected,8);
	filterUpload(enc,s->diffuse,albedo,8);
	id<MTLTexture> filtered = nil;
	for (unsigned frame=0; frame<64; frame++) {
		p.control.w = frame == 0;
		p.control.z = frame;
		filtered = giPixelDenoise(s,mc_frame_cmd(enc),&p);
		finish(enc);
	}
	giPixelCompose(s,mc_frame_cmd(enc),&p,scene,depth,testGpu,
	               giCompositePipeline(s,scene.pixelFormat,false,false),filtered,&g->current,false);
	float *result = pixels(enc,scene);
	double error = 0, energy = 0;
	for (unsigned y=4; y+4<h; y++) for (unsigned x=4; x+4<w; x++) for (int c=0;c<3;c++) {
		size_t k = 4*(x+w*y)+c;
		double expected = (float)material[k]*incident[c], delta = result[k]-expected;
		error += delta*delta;
		energy += expected*expected;
	}
	double rms = sqrt(error/energy);
	printf("DARK-MATERIAL-EDGES backend=%d relative_RMS=%.5f\n",s->denoisedLast,rms);
	check(rms < (s->denoisedLast == 2 ? .50 : .15), "preserve dark patterned materials under uniform light");
	free(material);
	free(albedo);
	free(reflected);
	free(result);
}

// Verify the complete demodulate, denoise and remodulate path against a
// known uniform incident light, including a perfectly black color channel.
static void checkDarkReflectance(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene,
                                 id<MTLTexture> depth, GiPixelParams p, float z, int method) {
	const float incident[3] = {.4f, .7f, .9f};
	const float colors[][3] = {{.2f,.4f,.7f}, {.009f,.005f,.002f},
	                           {.0003f,.001f,.003f}, {0,.0005f,.01f}};
	const _Float16 normal[4] = {0,0,1,0}, motion[2] = {0}, exposure = 1;
	const uint8_t zero = 0;
	const uint16_t encoded = (5u << 11u) | 2047u;
	p.screen = (simd_float4){scene.width, scene.height, s->w, s->h};
	p.prevViewProj = simd_inverse(p.invViewProj);
	p.movers = (simd_uint4){0};
	p.settings.y = 1;
	p.settings.z = method;
	clearDepth(enc, depth, z);
	fill(enc, s->rasterDepth, &z, 4);
	fill(enc, s->depth, &z, 4);
	fill(enc, s->normal, normal, 8);
	fill(enc, s->motion, motion, 4);
	fill(enc, s->reactive, &zero, 1);
	if (s->mask) fill(enc, s->mask, &zero, 1);
	if (s->exposure) fill(enc, s->exposure, &exposure, 2);

	double worstError = 0;
	for (unsigned i = 0; i < sizeof(colors)/sizeof(colors[0]); i++) {
		_Float16 guide[4] = {0,0,0,1}, reflected[4] = {0,0,0,1}, material[4] = {0};
		for (int c = 0; c < 3; c++) {
			material[c] = guide[c] = colors[i][c];
			reflected[c] = (float)guide[c] * incident[c];
		}
		memcpy(&material[3], &encoded, sizeof(encoded));
		fill(enc, s->material, material, 8);
		fill(enc, s->diffuse, guide, 8);
		fill(enc, s->raw, reflected, 8);
		id<MTLTexture> filtered = nil;
		for (unsigned frame = 0; frame < 64; frame++) {
			p.control.w = frame == 0;
			p.control.z = frame;
			filtered = giPixelDenoise(s, mc_frame_cmd(enc), &p);
			finish(enc);
		}
		int expectedBackend = method == 0 ? 1 : method == 1 && s->denoiser ? 2 : 3;
		check(s->denoisedLast == expectedBackend, "dark-material test uses requested denoiser");
		giPixelCompose(s, mc_frame_cmd(enc), &p, scene, depth, testGpu,
		               giCompositePipeline(s, scene.pixelFormat, false, false), filtered, &g->current, false);
		float *output = pixels(enc, scene);
		size_t center = 4 * (scene.width/2 + scene.width * (scene.height/2));
		for (int c = 0; c < 3; c++) {
			double expected = (float)guide[c] * incident[c];
			double measured = output[center+c];
			check(isfinite(measured), "dark-material response is finite");
			if (expected == 0) check(measured == 0, "zero reflectance absorbs all incident light");
			else worstError = fmax(worstError, fabs(measured/expected - 1));
		}
		free(output);
	}
	printf("DARK-REFLECTANCE backend=%d max_relative_error=%.6f\n", s->denoisedLast, worstError);
	check(worstError < .01, "dark materials preserve constant diffuse illumination");
	checkDarkMaterialEdges(s,g,enc,scene,depth,p,method == 1 && s->denoiser);
}
